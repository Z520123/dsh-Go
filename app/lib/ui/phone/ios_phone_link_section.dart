    final xctestFailure =
        view.failure != null && {PhoneLinkStep.xctestOn, PhoneLinkStep.xctestOff}.contains(view.failedStep)
        ? phoneLinkFailureText(l10n, view.failure!)
        : null;
    final inProcessFailure =
        view.failure != null && {PhoneLinkStep.inProcessOn, PhoneLinkStep.inProcessOff}.contains(view.failedStep)
        ? phoneLinkFailureText(l10n, view.failure!)
        : null;