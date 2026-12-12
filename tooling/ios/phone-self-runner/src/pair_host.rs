//! 本机配对：让这台 iPhone 把自己当成「可配对主机」，由 App 自己发一个配对邀请，
//! 用户在「设置 › 蓝牙与网络 › 本机配对」里输一次六位数字，App 就拿到了自己的配对文件。
//!
//! 和 pairing.rs 的区别：那里只是「读一个已经存在的配对文件」，这里才真的发起配对。
//! dsh-Go 原先只能导入外部给的配对文件（得先有电脑或 StikPair 才能生成），
//! 这一段补上的就是那个缺口。
//!
//! 整套流程：
//!   1. 生成主机身份（altIRK，下次还认得出这台 App）和一份空配对文件；
//!   2. 在本机 TCP 上监听，把端口和 TXT 记录交给 Swift，由它用 Bonjour 广播
//!      `_remotepairing-pairable-host._tcp`；
//!   3. 用户在「设置」里选中本 App，iPhone 连过来，走 SRP 配对；
//!   4. 六位数字通过事件回调给出来，App 显示给用户；
//!   5. 配对成功，把配对文件写到调用方给的路径（或直接交回内存，不落盘）。
//!
//! 任何一步失败或超时都发一条 `failed` 事件，绝不静默卡住。

use idevice::remote_pairing::{
    PAIRABLE_HOST_SERVICE_TYPE, PairableHost, PairableHostInfo, RpPairingFile, RpPairingSocket,
};
use serde_json::{Value, json};
use std::{
    net::SocketAddr,
    sync::{
        Arc, Mutex, OnceLock,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    time::Duration,
};
use tokio::net::TcpListener;

/// 等用户在「设置」里找到本 App 并输数字的时间。真机上第一次找入口常常要几分钟，
/// 给足十分钟；超过了就主动收，免得留一个还在监听的配对主机。
pub const PAIRING_LIMIT: Duration = Duration::from_secs(10 * 60);

/// 事件回调：参数是给调用的 App 的一段 JSON。
pub type PairEvent = Box<dyn Fn(Value) + Send + Sync>;

/// 一次进行中的配对。同一时刻只允许一个：iPhone 那边只会连一个主机。
struct Active {
    id: u64,
    /// 让正在跑的配对停下来的开关；被置起来就尽快收尾。
    cancelled: Arc<AtomicBool>,
    /// 跑这次配对的那个线程。取消时靠 cancelled 开关让它尽快收尾。
    thread: Option<std::thread::JoinHandle<()>>,
}

static ACTIVE: OnceLock<Mutex<Option<Active>>> = OnceLock::new();
static NEXT_ID: AtomicU64 = AtomicU64::new(1);

fn active() -> &'static Mutex<Option<Active>> {
    ACTIVE.get_or_init(|| Mutex::new(None))
}

/// 一次配对的输入。由 Swift 侧按 JSON 传进来。
pub struct Config {
    /// 广播出去时用的名字，也是写进配对文件的发送方名字，用户会在「设置」里看到它。
    pub host_name: String,
    /// 配对成功后把配对文件写到这里。None：只走事件交回内存，不落盘。
    pub out_path: Option<String>,
    /// 主机身份（altIRK）存这里，让 iPhone 下次还认得出这个 App。
    pub identity_path: Option<String>,
}

impl Config {
    /// 从 Swift 传来的 JSON 读配置。`host_name` 缺省用 "DSH Go"。
    pub fn from_json(value: &Value) -> Option<Self> {
        let host_name = value["host_name"].as_str().unwrap_or("DSH Go").to_string();
        // 名字会出现在「设置」里，也会写进配对文件，两边都当普通文本处理。
        let host_name = host_name.trim();
        if host_name.is_empty() || host_name.len() > 64 {
            return None;
        }
        Some(Self {
            host_name: host_name.to_string(),
            out_path: value["out_path"].as_str().filter(|p| !p.is_empty()).map(str::to_string),
            identity_path: value["identity_path"].as_str().filter(|p| !p.is_empty()).map(str::to_string),
        })
    }
}

/// 开始一次配对，返回这次配对的编号（取消时用它）。已经在配对时返回 None。
///
/// 事件（`emit` 收到的一律是 `{"event": ...}`）：
///   - `advertise`：要广播什么。`service_type`、`instance`、`port`、`txt` 都在这儿，
///     Swift 拿去建 `NetService` 发出去；
///   - `connected`：iPhone 连上来了，接下来会出数字；
///   - `pin`：六位数字，App 要显示给用户；
///   - `paired`：成功。带 `path`（若要求落盘）和 `pairing_base64`（内存里的那一份）；
///   - `failed`：失败，`detail` 说原因，`code` 给机器判断用。
/// 起一次配对：自己开一个线程，在上面跑单线程运行时。
///
/// 单线程运行时不会自己转，必须 block_on 驱动；而配对要等用户去「设置」里
/// 输数字，可能几分钟，不能占着调用方（Swift 主线程或别的运行时）。
pub fn start(config: Config, emit: PairEvent) -> Option<u64> {
    let mut slot = active().lock().ok()?;
    if let Some(current) = slot.as_ref() {
        if current.thread.as_ref().is_some_and(|handle| !handle.is_finished()) {
            return None;
        }
    }
    let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
    let cancelled = Arc::new(AtomicBool::new(false));
    let stop = cancelled.clone();
    let emit = Arc::new(emit);
    let thread = std::thread::Builder::new()
        .name("dsh-phone-pair".into())
        .stack_size(8 << 20)
        .spawn(move || {
            match tokio::runtime::Builder::new_current_thread().enable_all().build() {
                Ok(runtime) => runtime.block_on(run(id, config, stop, emit)),
                Err(_) => {}
            }
        })
        .ok()?;
    *slot = Some(Active { id, cancelled, thread: Some(thread) });
    Some(id)
}

/// 取消一次配对（编号对不上就什么都不做，免得误停新的一次）。
pub fn cancel(id: u64) -> bool {
    let mut slot = match active().lock() {
        Ok(slot) => slot,
        Err(_) => return false,
    };
    let Some(current) = slot.as_ref() else { return false };
    if current.id != id {
        return false;
    }
    current.cancelled.store(true, Ordering::SeqCst);
    *slot = None;
    true
}

/// 这次配对已经收尾（成功或失败），把位置让出来。
fn finish(id: u64) {
    if let Ok(mut slot) = active().lock() {
        if slot.as_ref().is_some_and(|a| a.id == id) {
            *slot = None;
        }
    }
}

async fn run(id: u64, config: Config, cancelled: Arc<AtomicBool>, emit: Arc<PairEvent>) {
    let outcome = tokio::time::timeout(PAIRING_LIMIT, pair(&config, &cancelled, &*emit)).await;
    let event = match outcome {
        // 成功时 pair() 已经发过 paired 事件，这里不再重复。
        Ok(Ok(())) => None,
        Ok(Err(failure)) => Some(failure),
        Err(_) => Some(Failure::new(
            "十分钟内没有在「设置」里完成配对，已经停止等待。再点一次可以重来。",
        ).code("pairing_timeout")),
    };
    if let Some(failure) = event {
        // 借用两个字段：detail 是 String，按值放进 json! 会把它移走。
        emit(json!({"event": "failed", "detail": &failure.detail, "code": failure.code}));
    }
    finish(id);
}

/// 一次失败：给用户看的话，和给程序判断的短码。
struct Failure {
    detail: String,
    code: &'static str,
}

impl Failure {
    fn new(detail: impl Into<String>) -> Self {
        Self { detail: detail.into(), code: "pairing_failed" }
    }
    fn code(mut self, code: &'static str) -> Self {
        self.code = code;
        self
    }
}

async fn pair(config: &Config, cancelled: &AtomicBool, emit: &PairEvent) -> Result<(), Failure> {
    // 主机身份：有了它，iPhone 下次还认得出这台 App，不用每次重新配。
    // 文件里是一个 16 字节的 altIRK；没有就写一份，长度不对就当没有。
    let mut info = PairableHostInfo::generate(&config.host_name, "Mac17,7");
    if let Some(path) = &config.identity_path {
        match std::fs::read(path).ok().filter(|bytes| bytes.len() == 16) {
            Some(bytes) => info.alt_irk.copy_from_slice(&bytes),
            None => {
                let _ = std::fs::write(path, info.alt_irk);
            }
        }
    }
    let mut file = RpPairingFile::generate(&config.host_name);
    let identifier = file.identifier().to_string();

    // IPv6 和 IPv4 都听：iPhone 从哪条进来都接得住。
    let listener = match TcpListener::bind(("::", 0)).await {
        Ok(listener) => listener,
        Err(_) => TcpListener::bind(("0.0.0.0", 0))
            .await
            .map_err(|error| Failure::new(format!("没法在本机监听配对端口：{error}")).code("pairing_listen"))?,
    };
    let addr: SocketAddr = listener
        .local_addr()
        .map_err(|error| Failure::new(format!("读不到监听地址：{error}")).code("pairing_listen"))?;

    // 广播出去的东西，交给 Swift 建 NetService。
    let txt: serde_json::Map<String, Value> = info
        .mdns_txt_records(&identifier)
        .into_iter()
        .map(|(key, value)| (key, Value::String(value)))
        .collect();
    emit(json!({
        "event": "advertise",
        "service_type": PAIRABLE_HOST_SERVICE_TYPE.trim_end_matches(".local."),
        "instance": identifier,
        "port": addr.port(),
        "txt": txt,
    }));

    if cancelled.load(Ordering::SeqCst) {
        return Err(Failure::new("配对被取消了").code("pairing_cancelled"));
    }

    // 等 iPhone 连过来。取消不能靠 abort（这个线程是自己起的），
    // 所以每半秒看一次取消开关：被取消就立刻收摊，端口随之释放。
    let (stream, peer) = loop {
        if cancelled.load(Ordering::SeqCst) {
            // 取消也必须留下一条收尾事件，否则 App 会一直等在 continuation 上。
            return Err(Failure::new("配对被取消了").code("pairing_cancelled"));
        }
        match tokio::time::timeout(Duration::from_millis(500), listener.accept()).await {
            Ok(Ok(accepted)) => break accepted,
            Ok(Err(error)) => {
                return Err(Failure::new(format!("iPhone 没有连过来：{error}")).code("pairing_accept"))
            }
            // 半秒内没人连：回到循环开头再看一眼取消开关。
            Err(_) => continue,
        }
    };
    emit(json!({"event": "connected", "peer": peer.to_string()}));

    let mut host = PairableHost::new(RpPairingSocket::new_device(stream), info);
    host.accept(&mut file, |pin| {
        emit(json!({"event": "pin", "pin": pin}));
        async {}
    })
    .await
    .map_err(|error| match error {
        // 用户取消是正常结局，不是故障，别当错误重试。
        // 注意 UserDeniedPairing 只在 idevice 的 lockdown 配对（feature = "pair"）里有，
        // 这条走的是远程配对，编译时看不到那个变体，不能一起匹配。
        idevice::IdeviceError::CanceledByUser => {
            Failure::new("配对被取消了").code("pairing_cancelled")
        }
        other => Failure::new(format!("配对没有完成：{other}")).code("pairing_refused"),
    })?;

    // 原样交出去：dsh-Go 的配对记录校验只认 private_key / public_key /
    // identifier / alt_irk，别的字段会被它规范化时丢掉；这里再包一层 XML
    // 反而会让格式对不上。配对文件本身就带好了该有的东西。
    let bytes = file.to_bytes();

    if let Some(path) = &config.out_path {
        std::fs::write(path, &bytes)
            .map_err(|error| Failure::new(format!("配对成了，但配对文件写不进去：{error}")).code("pairing_save"))?;
    }

    // 配对文件是能直接连手机的凭据：只在事件里交一次，不写日志、不进诊断。
    use base64::{Engine as _, engine::general_purpose::STANDARD};
    emit(json!({
        "event": "paired",
        "path": config.out_path.clone().unwrap_or_default(),
        "pairing_base64": STANDARD.encode(&bytes),
    }));
    Ok(())
}
