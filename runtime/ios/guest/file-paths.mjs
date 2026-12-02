import { FsError } from '@deepseek-ai/dsh-fs';
import { GuestPaths } from './paths.mjs';

// 只接受 guest 命名空间里的路径：/workspace、/tmp，以及宿主公开的 /dsh-home。
const aliasFor = guestHome => path => path === '/workspace' || path.startsWith('/workspace/')
  || path === '/tmp' || path.startsWith('/tmp/')
  || (guestHome !== undefined && (path === '/dsh-home' || path.startsWith('/dsh-home/')));

// The iOS file tools supply the immutable session root. Ordinary provider
// calls and remote filesystems keep their existing path contract.
export function guestFilePath(path, options, subprocess, { followFinalLink = true } = {}, temporaryRoot) {
  const guestHome = globalThis[Symbol.for('dsh.go.ios.guest.owner')]?.appHome;
  if (!options || !Object.hasOwn(options, 'iosGuestWorkspaceRoot') || !aliasFor(guestHome)(path)) return path;
  try {
    const paths = new GuestPaths({
      workspaceRoot: options.iosGuestWorkspaceRoot,
      temporaryRoot,
      appHome: guestHome,
      // DSH_HOME 被显式公开为 /dsh-home 时不再算被保护路径。
      forbiddenRoots: [process.env.DSH_HOME, process.env.DSH_AGENTS_HOME]
        .filter(Boolean)
        .filter(root => guestHome === undefined || root !== guestHome),
    });
    // Host paths may themselves live below /tmp in a validation environment.
    // Recognize configured host roots before interpreting the guest spelling.
    if (subprocess?.isHostPath(path)) return path;
    return paths.toHost(path, { followFinalLink });
  } catch (error) {
    if (error.code !== 'EACCES') throw error;
    throw new FsError(error.message, 'FS_SANDBOX_DENIED', { cause: error });
  }
}
