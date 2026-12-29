// l10n-ignore-file: the zeconnect screens are shown in English only
/// Settings → Connect an app: pair with an app from its `zeconnect1:` code,
/// compare the confirmation code, and approve the app's payment requests on
/// Vizor's own review screen.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:zeconnect_wallet/zeconnect_wallet.dart'
    hide PreparedPayment, PreparedSwap, requestTotalZat, ZeconnectHandoff;

import '../../core/l10n/l10n.dart';
import '../../core/layout/mobile/mobile_top_nav.dart';
import '../../core/theme/app_theme.dart';
import '../../core/widgets/app_button.dart';
import '../../core/widgets/app_icon.dart';
import '../../core/widgets/app_loading_icon.dart';
import '../../core/widgets/mobile/mobile_address_verify_sheet.dart';
import '../../core/widgets/mobile/mobile_transaction_progress_screen.dart';
import '../../core/widgets/review_info_row.dart';
import '../../core/widgets/review_wrap_card.dart';
import '../../providers/account_provider.dart';
import '../address_scan/widgets/mobile_address_scan_view.dart';
import '../send/widgets/send_review_layout.dart';
import 'zeconnect_consent.dart';
import 'zeconnect_format.dart' show formatZec, shortPayeeAddress;
import 'zeconnect_handoff.dart';
import 'zeconnect_hub.dart';
import 'zeconnect_logic.dart'
    show PayEnd, ReviewPayment, notBuilt, requestTotalZat;
import 'zeconnect_pay.dart';
import 'zeconnect_swap.dart';
import 'zeconnect_widgets.dart';

Future<String?> _scanOffer(BuildContext context) =>
    Navigator.of(context).push<String>(
      MaterialPageRoute<String>(
        fullscreenDialog: true,
        builder: (routeContext) => Scaffold(
          body: MobileAddressScanView(
            caption: "Scan the app's connect code",
            steadyHint: 'Keep the code steady and fully visible.',
            // The core decides what the text is; nothing is judged here.
            resolve: (raw) async => MobileScanOutcome.accepted(raw),
            onScanned: (raw) => Navigator.of(routeContext).pop(raw),
            onClose: () => Navigator.of(routeContext).pop(),
          ),
        ),
      ),
    );

/// What a connected app learns without a tap (CONNECT §6.5, §8).
const _kCanCheck =
    'It can also ask whether transactions it names paid this account, and how much.';

String _describe(AppLocalizations l10n, Object? e) => switch (e) {
  null => '',
  ZeconnectUnavailable() => zeconnectUnavailableText(l10n, e),
  StateError() when e.message.contains('already active') =>
    'The test wallet is already connecting to or connected with an app. '
        'Disconnect it first.',
  ConnectErrorExceptionExpired() => 'That code has expired. Ask the app for a new one.',
  ConcurrentOffers() =>
    'Two apps tried to connect at once, so neither was connected. Try again from the app.',
  ConnectErrorExceptionMalformed() => 'That is not an app connect code.',
  ConnectErrorExceptionWrongNetwork() => 'That app is on another network.',
  MailboxException() => 'The relay could not be reached; retrying.',
  _ => '$e',
};

/// Whether a refused handoff is shown: only when no session or pairing is
/// in progress ([phase] idle), or the feature could not open (null, where
/// the screen says why it is unavailable).
bool refusalShown(WalletPhase? phase) => phase == null || phase == WalletPhase.idle;

/// [child] in the wallet's look: the wallet's [AppTheme] for its own
/// widgets, and the Material theme the bills screens draw from its tokens.
/// Light and dark follow [AppColors].
class _VizorThemed extends StatelessWidget {
  const _VizorThemed({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => WalletThemed(
    child: Builder(
      builder: (context) => Theme(
        data: zeconnectTheme(Theme.of(context), context.colors),
        child: child,
      ),
    ),
  );
}

/// Body text in the wallet's secondary colour.
Text _note(BuildContext context, String text, {Key? key, TextAlign? align}) =>
    Text(
      text,
      key: key,
      textAlign: align,
      style: AppTypography.bodyMedium.copyWith(
        color: context.colors.text.secondary,
      ),
    );

/// The pairing's action stack: [ReviewButtonsStack]'s 44px primary pill over
/// its ghost secondary, at its 196px minimum width, with a key on each
/// button for the device tests that tap them. The primary, which pairs,
/// waits as [ConsentWait] says.
class _ReviewActions extends StatelessWidget {
  const _ReviewActions({
    required this.primaryLabel,
    required this.primaryKey,
    required this.onPrimary,
    required this.secondaryLabel,
    required this.secondaryKey,
    required this.onSecondary,
  });

  final String primaryLabel;
  final Key primaryKey;
  final VoidCallback? onPrimary;
  final String secondaryLabel;
  final Key secondaryKey;
  final VoidCallback? onSecondary;

  static const _minButtonWidth = 196.0;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      ConsentWait(
        action: primaryKey,
        onPressed: onPrimary,
        builder: (context, onPressed) => AppButton(
          key: primaryKey,
          onPressed: onPressed,
          minWidth: _minButtonWidth,
          child: Text(primaryLabel, textAlign: TextAlign.center),
        ),
      ),
      const SizedBox(height: AppSpacing.s),
      AppButton(
        key: secondaryKey,
        onPressed: onSecondary,
        variant: AppButtonVariant.ghost,
        minWidth: _minButtonWidth,
        child: Text(secondaryLabel),
      ),
    ],
  );
}

/// The two choices of a review, shown together once the fee or the quote is
/// known: Decline and Approve, or Cancel payment and Try again when the wallet
/// cannot pay. They stand side by side: what opens above them (a token id)
/// moves neither to where the other was. The second waits as [ConsentWait]
/// says. Labels wrap.
class _ReviewChoice extends StatelessWidget {
  const _ReviewChoice({
    required this.declineKey,
    required this.onDecline,
    required this.answerKey,
    required this.answerLabel,
    required this.onAnswer,
    this.declineLabel = 'Decline',
    this.answerIconName,
  });

  final Key declineKey;
  final String declineLabel;
  final VoidCallback? onDecline;
  final Key answerKey;
  final String answerLabel;
  final VoidCallback? onAnswer;
  final String? answerIconName;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(
        flex: 2,
        child: AppButton(
          key: declineKey,
          onPressed: onDecline,
          variant: AppButtonVariant.ghost,
          expand: true,
          constrainContent: true,
          growWithContent: true,
          child: Text(declineLabel, textAlign: TextAlign.center),
        ),
      ),
      const SizedBox(width: AppSpacing.s),
      Expanded(
        flex: 3,
        child: ConsentWait(
          action: answerKey,
          onPressed: onAnswer,
          builder: (context, onPressed) => AppButton(
            key: answerKey,
            onPressed: onPressed,
            expand: true,
            constrainContent: true,
            growWithContent: true,
            leading: answerIconName == null ? null : AppIcon(answerIconName!),
            child: Text(answerLabel, textAlign: TextAlign.center),
          ),
        ),
      ),
    ],
  );
}

/// The review while the fee or the quote is worked out: neither answer can be
/// given yet; Back leaves the request listed on Connect an app.
class _Working extends StatelessWidget {
  const _Working(this.what);

  final String what;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      const AppLoadingIcon(size: AppIconSize.large),
      const SizedBox(height: AppSpacing.s),
      _note(context, what, align: TextAlign.center),
    ],
  );
}

/// One label and value row of a [ReviewWrapCard], in [ReviewListRow]'s
/// 32px layout and type, with [valueKey] on the value's [Text] (device
/// tests read the fee from it).
class _ReviewValueRow extends StatelessWidget {
  const _ReviewValueRow({
    required this.label,
    required this.value,
    this.valueKey,
  });

  final String label;
  final String value;
  final Key? valueKey;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    final style = AppTypography.bodyMediumStrong;
    return SizedBox(
      height: 32,
      child: Row(
        children: [
          Padding(
            padding: const EdgeInsets.all(AppSpacing.xxs),
            child: Text(
              label,
              style: style.copyWith(color: colors.text.secondary),
            ),
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.xs,
                AppSpacing.xxs,
                AppSpacing.xxs,
                AppSpacing.xxs,
              ),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerRight,
                child: Text(
                  value,
                  key: valueKey,
                  maxLines: 1,
                  textAlign: TextAlign.right,
                  style: style.copyWith(color: colors.text.accent),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class ZeconnectScreen extends ConsumerStatefulWidget {
  const ZeconnectScreen({super.key});

  @override
  ConsumerState<ZeconnectScreen> createState() => _ZeconnectScreenState();
}

class _ZeconnectScreenState extends ConsumerState<ZeconnectScreen> {
  final _offer = TextEditingController();
  String? _error;

  /// A confirmation is under way: it is saved and sent to the app before
  /// the screen changes, so a second tap does nothing meanwhile.
  bool _confirming = false;
  bool _busy = false;
  late final ZeconnectHandoffIntake _intake;
  ProviderSubscription<ZeconnectHandoff?>? _handoff;
  ProviderSubscription<bool>? _lock;

  /// Android: the app a pairing of §2.2 returns to, once read: its label and
  /// its package, since any app may choose its label (CONNECT §2.2).
  String? _fromLabel;

  /// What the approval says of the app (§2.2). Android says which app handed
  /// the offer over ([_fromLabel]). On iOS the host of its return link is the
  /// app's own claim, and nothing says that it is the app at that host.
  String _source(WalletConnector c) {
    if (defaultTargetPlatform != TargetPlatform.iOS) {
      return 'Opened from ${_fromLabel ?? 'an app on this phone'}. Approve only if you just '
          'tapped Connect there.';
    }
    final host = Uri.tryParse(c.app?.returnLink ?? '')?.host ?? '';
    return '${host.isEmpty ? 'The test wallet cannot check which app this is.' : 'This app says it is $host. The test wallet cannot check that.'} '
        'Approve only if you just tapped Connect in that app.';
  }

  /// Rebuilds each second while a pairing of §2.2 awaits approval, for the
  /// countdown on Approve.
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    ref.read(zeconnectHubProvider).ensureOpen();
    _intake = ref.read(zeconnectHandoffIntakeProvider.notifier)..screenOpened();
    _handoff = ref.listenManual(zeconnectHandoffIntakeProvider, (_, next) {
      if (next != null) scheduleMicrotask(_takeHandoff);
    });
    _lock = ref.listenManual(zeconnectLockedProvider, (_, locked) {
      if (!locked) scheduleMicrotask(_takeHandoff);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _takeHandoff());
    _hub = ref.read(zeconnectHubProvider)..addListener(_sendWake);
  }

  late final ZeconnectHub _hub;
  bool _waking = false;

  /// Hands the app a wake or a return (§2.2): on iOS by opening [link] as a
  /// Universal Link only; on Android as the RETURN intent carrying [text] to
  /// the package that handed the offer over ([pkg]). False when no app took
  /// it.
  Future<bool> _deliver(String? pkg, String link, String text) async {
    final ch = ref.read(zeconnectHandoffChannelProvider);
    if (defaultTargetPlatform == TargetPlatform.iOS) return ch.openReturnLink(link);
    return pkg != null && await ch.returnTo(pkg, text);
  }

  /// §2.2 turns: once message 1 is stored the app is woken ([_deliver]). A
  /// wake that cannot be delivered ends the pairing: the app never answers.
  Future<void> _sendWake() async {
    final c = _hub.connector;
    final pkg = _hub.returnPackage;
    if (_waking || c == null || c.wake == null) return;
    _waking = true;
    try {
      final wake = c.takeWake()!;
      final sent = await _deliver(pkg, wake.link, wake.text);
      if (!sent) {
        await _hub.reject();
        if (mounted) setState(() => _error = 'Could not reach the app to connect. Try again from the app.');
      }
    } finally {
      _waking = false;
    }
  }

  @override
  void dispose() {
    _hub.removeListener(_sendWake);
    _tick?.cancel();
    _handoff?.close();
    _lock?.close();
    _intake.screenClosed();
    _offer.dispose();
    super.dispose();
  }

  /// An offer an app on this phone handed over starts pairing at once; the
  /// confirmation code is the person's consent (zeconnect CONNECT §2.1).
  /// A handoff that carried no valid offer is shown only while nothing is
  /// paired or pairing: over a session it is no pairing attempt, and is
  /// dropped. While the wallet is locked nothing is read: it waits in the
  /// intake for the unlock.
  Future<void> _takeHandoff() async {
    if (!mounted || ref.read(zeconnectHandoffIntakeProvider) == null) return;
    if (ref.read(zeconnectLockedProvider)) return;
    try {
      await _hub.ensureOpen();
    } on Object catch (e) {
      debugPrint('zeconnect: not opened for a handoff: ${e.runtimeType}');
    }
    // Locked while the hub opened.
    if (!mounted || ref.read(zeconnectLockedProvider)) return;
    switch (_intake.take()) {
      case null:
        return;
      case ZeconnectHandoffRefusal(:final reason):
        final hub = ref.read(zeconnectHubProvider);
        await hub.ensureOpen();
        if (!mounted || !refusalShown(hub.connector?.phase)) return;
        setState(() => _error = reason);
      case ZeconnectHandoffOffer(:final text, :final launchedFrom):
        await _pair(text, handedOver: true, from: launchedFrom);
      case ZeconnectHandoffConcurrent():
        await _hub.refuseConcurrentOffers();
        if (!mounted) return;
        setState(() => _error = _describe(context.l10n, const ConcurrentOffers()));
      case ZeconnectHandoffWake():
        // The app's turn is done: read message 2 now.
        final c = ref.read(zeconnectHubProvider).connector;
        if (c != null) await c.onForeground();
    }
  }

  /// [from]: the package that handed the offer over and shared its
  /// identity; with it the app is approved here without a code (§2.2).
  Future<void> _pair(String text, {bool handedOver = false, String? from}) async {
    setState(() {
      _busy = true;
      _error = null;
      _fromLabel = null;
    });
    final hub = ref.read(zeconnectHubProvider);
    final o = await hub.pair(text, handedOver: handedOver, returnPackage: from);
    final label = from == null ? null : await ref.read(zeconnectHandoffChannelProvider).appLabel(from);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _fromLabel = from == null ? null : launcherName(label, from);
      if (o case Refused(:final cause)) _error = _describe(context.l10n, cause);
    });
    _tick?.cancel();
    if (handedOver && o is Done) {
      _tick = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) return;
        final left = hub.connector?.approveSecondsLeft;
        if (left == null && hub.connector?.phase != WalletPhase.handshaking) _tick?.cancel();
        setState(() {});
      });
    }
  }

  Future<void> _confirm(ZeconnectHub hub) async {
    final account = ref.read(accountProvider).value?.activeAccountUuid;
    if (account == null) {
      setState(() => _error = 'Open an account first.');
      return;
    }
    if (_confirming) return;
    _confirming = true;
    final pkg = hub.returnPackage;
    Outcome<HandoffReturn?> o;
    try {
      o = await hub.confirm(account);
    } on Object catch (e) {
      o = Refused(e); // the account could not be saved
    }
    _confirming = false;
    if (!mounted && o is Refused) return;
    if (mounted && o is Done) setState(() => _error = null);
    if (o case Refused(:final cause)) setState(() => _error = _describe(context.l10n, cause));
    if (o case Done(value: final ret?)) {
      _tick?.cancel();
      final returned = await _deliver(pkg, ret.link, ret.retText);
      if (!returned) {
        // The app never learns of the approval: the session is dropped.
        await hub.disconnect();
        if (mounted) setState(() => _error = 'Could not return to the app, so the test wallet disconnected it.');
      } else if (mounted) {
        // The person is back in the app. Vizor waits at its home, where the
        // app's next request opens its review.
        _toHome(context);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final hub = ref.watch(zeconnectHubProvider);
    return _VizorThemed(
      child: Builder(
        builder: (context) => Scaffold(
          appBar: AppBar(title: const Text('Connect an app')),
          body: SafeArea(
            child: ListenableBuilder(
              listenable: hub,
              builder: (context, _) => ListView(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.sm,
                  vertical: AppSpacing.md,
                ),
                children: [
                  if (hub.unavailable != null)
                    _note(
                      context,
                      zeconnectUnavailableText(
                        context.l10n,
                        hub.unavailable!,
                      ),
                      key: const Key('zeconnect_unavailable'),
                      align: TextAlign.center,
                    )
                  else if (hub.connector == null)
                    const Center(
                      child: AppLoadingIcon(size: AppIconSize.large),
                    )
                  else
                    ..._body(context, hub, hub.connector!),
                  if (_error != null) ...[
                    const SizedBox(height: AppSpacing.s),
                    Text(
                      _error!,
                      key: const Key('zeconnect_error'),
                      textAlign: TextAlign.center,
                      style: AppTypography.bodyMedium.copyWith(
                        color: context.colors.text.destructive,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _body(BuildContext context, ZeconnectHub hub, WalletConnector c) {
    final colors = context.colors;
    switch (c.phase) {
      case WalletPhase.idle:
        return [
          if (c.ended == SessionEnd.byApp) ...[
            const NoticeCard(message: 'The app ended the connection.'),
            const SizedBox(height: AppSpacing.s),
          ],
          _note(
            context,
            'An app such as Splitz shows a connect code. Scan it, then check '
            'that both screens show the same six digits. The app never holds '
            'your keys: every payment it asks for is approved here.',
            align: TextAlign.center,
          ),
          const SizedBox(height: AppSpacing.md),
          Center(
            child: AppButton(
              key: const Key('zeconnect_scan'),
              minWidth: _ReviewActions._minButtonWidth,
              onPressed: _busy
                  ? null
                  : () async {
                      final text = await _scanOffer(context);
                      if (text != null) await _pair(text);
                    },
              leading: const AppIcon(AppIcons.qr),
              child: const Text('Scan connect code'),
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          TextField(
            key: const Key('zeconnect_offer_field'),
            controller: _offer,
            style: AppTypography.bodyMedium.copyWith(color: colors.text.primary),
            decoration: const InputDecoration(labelText: 'Or paste the code'),
          ),
          const SizedBox(height: AppSpacing.s),
          Center(
            child: AppButton(
              key: const Key('zeconnect_paste_connect'),
              variant: AppButtonVariant.secondary,
              minWidth: _ReviewActions._minButtonWidth,
              onPressed: _busy ? null : () => _pair(_offer.text),
              child: const Text('Connect'),
            ),
          ),
        ];
      case WalletPhase.handshaking:
        return [
          Text(
            'Connecting to ${c.offerAppName ?? 'the app'}…',
            textAlign: TextAlign.center,
            style: AppTypography.bodyLarge.copyWith(color: colors.text.primary),
          ),
          const SizedBox(height: AppSpacing.md),
          const Center(child: AppLoadingIcon(size: AppIconSize.large)),
          const SizedBox(height: AppSpacing.md),
          Center(
            child: AppButton(
              variant: AppButtonVariant.ghost,
              minWidth: _ReviewActions._minButtonWidth,
              onPressed: hub.reject,
              child: const Text('Cancel'),
            ),
          ),
        ];
      case WalletPhase.confirming when c.handoff:
        final left = c.approveSecondsLeft ?? 0;
        final clock = '${left ~/ 60}:${(left % 60).toString().padLeft(2, '0')}';
        return [
          _note(
            context,
            'Connect ${c.app?.appName ?? 'this app'} to the test wallet?',
            align: TextAlign.center,
          ),
          const SizedBox(height: AppSpacing.s),
          _note(
            context,
            '${_source(c)} It can then ask the test wallet for payments; you approve each one. $_kCanCheck',
            align: TextAlign.center,
          ),
          const SizedBox(height: AppSpacing.md),
          Center(
            child: _ReviewActions(
              primaryKey: const Key('zeconnect_approve'),
              primaryLabel: 'Approve · $clock',
              onPrimary: left > 0 ? () => _confirm(hub) : null,
              secondaryKey: const Key('zeconnect_reject'),
              secondaryLabel: 'Reject',
              onSecondary: hub.reject,
            ),
          ),
        ];
      case WalletPhase.confirming:
        return [
          _note(
            context,
            '${c.app?.appName ?? 'The app'} shows this code:',
            align: TextAlign.center,
          ),
          const SizedBox(height: AppSpacing.s),
          Text(
            c.confirmationCode ?? '',
            key: const Key('zeconnect_code'),
            textAlign: TextAlign.center,
            style: AppTypography.displayLarge.copyWith(
              color: colors.text.accent,
              letterSpacing: 4,
            ),
          ),
          const SizedBox(height: AppSpacing.s),
          _note(context, _kCanCheck, align: TextAlign.center),
          const SizedBox(height: AppSpacing.md),
          Center(
            child: _ReviewActions(
              primaryKey: const Key('zeconnect_confirm'),
              primaryLabel: 'The codes match',
              onPrimary: () => _confirm(hub),
              secondaryKey: const Key('zeconnect_reject'),
              secondaryLabel: 'They differ',
              onSecondary: hub.reject,
            ),
          ),
        ];
      case WalletPhase.paired:
        return [
          Text(
            'Connected to ${c.app?.appName ?? 'an app'}',
            key: const Key('zeconnect_paired'),
            textAlign: TextAlign.center,
            style: AppTypography.bodyLarge.copyWith(
              color: colors.text.accent,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SectionLabel('Payment requests'),
          if (hub.requests.isEmpty && hub.swapRequests.isEmpty)
            _note(context, 'No payment requests.')
          else ...[
            for (final r in hub.swapRequests)
              RowCard(
                key: Key('zeconnect_swap_request_${r.requestIdHex}'),
                onTap: () {
                  // Claimed first: a review the request already has, from
                  // the list or opened for the person, is not opened again.
                  if (!hub.claimReview(r.requestIdHex)) return;
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => ZeconnectSwapReviewScreen(request: r),
                    ),
                  );
                },
                // The asset is named on the review, by Vizor's own name for
                // what the identifier resolves to (SWAP §2 rule 6).
                child: CardLine(
                  title: 'Swap payment',
                  trailing: formatZec(r.payment.zat),
                  chevron: true,
                ),
              ),
            for (final r in hub.requests)
              RowCard(
                key: Key('zeconnect_request_${r.requestIdHex}'),
                onTap: () {
                  if (!hub.claimReview(r.requestIdHex)) return;
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => ZeconnectReviewScreen(request: r),
                    ),
                  );
                },
                child: CardLine(
                  title:
                      '${r.payments.length} '
                      '${r.payments.length == 1 ? 'payee' : 'payees'}',
                  trailing: formatZec(requestTotalZat(r.payments)),
                  chevron: true,
                ),
              ),
          ],
          if (c.lastError != null) ...[
            const SizedBox(height: AppSpacing.s),
            ReviewNote(
              _describe(context.l10n, c.lastError),
              textKey: const Key('zeconnect_last_error'),
            ),
          ],
          const SizedBox(height: AppSpacing.md),
          Center(
            child: AppButton(
              key: const Key('zeconnect_disconnect'),
              variant: AppButtonVariant.secondary,
              minWidth: _ReviewActions._minButtonWidth,
              onPressed: hub.disconnect,
              child: const Text('Disconnect'),
            ),
          ),
        ];
    }
  }
}

/// How the review screen proposes, releases and pays a request: Vizor's
/// own send path ([vizor]) unless a test supplies another.
class ZeconnectPayDeps {
  const ZeconnectPayDeps({
    required this.prepare,
    required this.release,
    required this.pay,
  });

  final Future<(PreparedPayment?, String?)> Function(
    WidgetRef ref,
    ZeconnectHub hub,
    IncomingRequest request,
  )
  prepare;
  final Future<void> Function(WidgetRef ref, PreparedPayment p) release;
  final Future<PayEnd> Function(
    WidgetRef ref,
    ZeconnectHub hub,
    PreparedPayment p,
  )
  pay;

  static const vizor = ZeconnectPayDeps(
    prepare: _vizorPrepare,
    release: releasePayment,
    pay: _vizorPay,
  );
}

/// The [ZeconnectPayDeps] of a review screen given none: Vizor's own send
/// path, unless overridden (tests).
final zeconnectPayDepsProvider = Provider<ZeconnectPayDeps>(
  (ref) => ZeconnectPayDeps.vizor,
);

Future<(PreparedPayment?, String?)> _vizorPrepare(
  WidgetRef ref,
  ZeconnectHub hub,
  IncomingRequest request,
) => preparePayment(ref: ref, hub: hub, request: request);

Future<PayEnd> _vizorPay(WidgetRef ref, ZeconnectHub hub, PreparedPayment p) =>
    payAndAnswer(ref: ref, hub: hub, p: p);

/// What both review screens do when a request ends before it is approved: it
/// expired, the app withdrew it, or the session ended (CONNECT §5.4, §6.7). Its
/// Approve goes, and the screen says which.
mixin _ReviewedRequest<W extends ConsumerStatefulWidget> on ConsumerState<W> {
  PendingRequest get _reviewed;
  String get _requestIdHex => _reviewed.requestIdHex;

  /// Releases what was prepared for the request; nothing was signed.
  void _discardPrepared() {}

  late final ZeconnectHub _hub;

  /// The app's name as the session gave it when the review opened; null
  /// without a session.
  String? _appName;
  bool _hadSession = false;

  /// An answer is being given, or the payment is under way.
  bool _sending = false;
  bool _approving = false;
  PayEnd? _end;

  /// Which side had ended the session when [_end] was set, if one had.
  bool _endedByApp = false;

  /// Whether the review is over: the back gesture may leave it.
  bool get _over => _end != null;

  AppLifecycleListener? _onReturn;

  /// The person left the wallet and came back to a review already over.
  bool _returnedToEnd = false;
  bool _leaving = false;

  /// Whether the end shown may be closed for the next request: nothing was
  /// sent, or the app was told it was. Any other end warns against paying
  /// again and stays until the person closes it.
  bool get _endMayClose => switch (_end) {
    PayEnd(answer: Declined() || NotBuilt()) => true,
    PayEnd(answer: Broadcast(), :final told) => told,
    PayEnd(
      bar: SigningBar.expired || SigningBar.withdrawn || SigningBar.ended,
    ) =>
      true,
    _ => false,
  };

  /// Closes an ended review as Done does when another request waits and the
  /// person has just come back to the wallet. While they are looking at the
  /// end, the next request waits for Done: its Approve would appear where
  /// Done was.
  void _makeWay() {
    if (_leaving || !_returnedToEnd || !_endMayClose || !_hub.requestWaits) {
      return;
    }
    _leaving = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _leaving = false;
      if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? false)) return;
      _toHome(context);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _openReview() {
    _onReturn = AppLifecycleListener(
      onShow: () {
        _returnedToEnd = _over;
        _makeWay();
      },
    );
    _hub = ref.read(zeconnectHubProvider)
      ..reviewOpened(_requestIdHex)
      ..addListener(_onHub);
    _hadSession = _hub.connector != null;
    _appName = _hub.connector?.app?.appName;
    if (_gone case final bar?) _finish(PayEnd.notSigned(bar));
  }

  void _finish(PayEnd end) {
    _end = end;
    _endedByApp = _hub.endedByApp;
  }

  void _closeReview() {
    _onReturn?.dispose();
    _hub
      ..removeListener(_onHub)
      ..reviewClosed(_requestIdHex);
  }

  /// Why the request can no longer be decided on; null while it can.
  SigningBar? get _gone =>
      _hadSession ? _hub.signingBar(_reviewed.requestId) : null;

  /// An answer or a payment under way finds the end of the request itself,
  /// and says how it ended.
  void _onHub() {
    if (!mounted) return;
    if (_over) return _makeWay();
    if (_sending) return;
    final bar = _gone;
    if (bar == null) return;
    _discardPrepared();
    setState(() => _finish(PayEnd.notSigned(bar)));
  }

  /// Gives [answer] with [send] and shows it.
  Future<void> _give(
    Answer answer,
    Future<Outcome<void>> Function(Answer answer) send,
  ) async {
    if (_gone case final bar?) {
      if (mounted) setState(() => _finish(PayEnd.notSigned(bar)));
      return;
    }
    final told = _hub.reaches(await send(answer));
    if (mounted) setState(() => _finish(PayEnd(answer, told: told)));
  }

  /// Runs [pay] unless the request has ended.
  Future<void> _approveWith(Future<PayEnd> Function() pay) async {
    if (_sending || _over) return;
    if (_gone != null) return _onHub();
    setState(() {
      _sending = true;
      _approving = true;
    });
    final end = await pay();
    if (mounted) setState(() => _finish(end));
  }

  String get _shownAppName => _appName ?? 'The app';

  /// The app's name is its own claim (§6.2 rule 13).
  List<Widget> _appNameClaim(BuildContext context) => [
    if (_appName case final app?)
      ReviewNote(
        context.l10n.zeconnectAppNameClaim(app),
        warning: false,
        iconName: AppIcons.help,
        textKey: const Key('zeconnect_app_name_claim'),
      ),
  ];
}

/// [why] a request cannot be paid, and for a balance too low what may change
/// it: received coins can be spent only after some confirmations.
String cannotPayText(String? why) {
  final text = why ?? 'unknown reason.';
  return text.contains('Insufficient balance')
      ? '$text\n\nIf your coins just arrived, wait a few minutes and try again.'
      : text;
}

/// One request, approved or declined on Vizor's screen. The proposal is
/// made when the screen opens, so the fee shown is the fee signed.
class ZeconnectReviewScreen extends ConsumerStatefulWidget {
  const ZeconnectReviewScreen({super.key, required this.request, this.deps});
  final IncomingRequest request;

  /// [zeconnectPayDepsProvider] when null.
  final ZeconnectPayDeps? deps;

  @override
  ConsumerState<ZeconnectReviewScreen> createState() =>
      _ZeconnectReviewScreenState();
}

class _ZeconnectReviewScreenState extends ConsumerState<ZeconnectReviewScreen>
    with _ReviewedRequest {
  late final ZeconnectPayDeps _deps =
      widget.deps ?? ref.read(zeconnectPayDepsProvider);
  PreparedPayment? _prepared;
  String? _cannot;
  bool _preparing = true;

  @override
  PendingRequest get _reviewed => widget.request;

  @override
  void _discardPrepared() {
    final p = _prepared;
    _prepared = null;
    if (p != null) unawaited(_deps.release(ref, p));
  }

  @override
  void initState() {
    super.initState();
    _openReview();
    if (!_over) _prepare();
  }

  @override
  void dispose() {
    _closeReview();
    super.dispose();
  }

  Future<void> _prepare() async {
    final (p, why) = await _deps.prepare(
      ref,
      ref.read(zeconnectHubProvider),
      widget.request,
    );
    if (!mounted || _over) {
      if (p != null) await _deps.release(ref, p);
      return;
    }
    setState(() {
      _prepared = p;
      _cannot = why;
      _preparing = false;
    });
  }

  /// Prepares the request again, for coins that could not be spent yet.
  Future<void> _retry() async {
    if (_sending || _over || _preparing) return;
    setState(() {
      _preparing = true;
      _cannot = null;
    });
    await _prepare();
  }

  Future<void> _decline() async {
    final p = _prepared;
    setState(() => _sending = true);
    if (p != null) await _deps.release(ref, p);
    await _give(
      const Declined(),
      (a) => _hub.answer(widget.request.requestId, a),
    );
  }

  Future<void> _notBuilt() async {
    setState(() => _sending = true);
    await _give(
      notBuilt(_cannot ?? 'The test wallet cannot pay this request.'),
      (a) => _hub.answer(widget.request.requestId, a),
    );
  }

  Future<void> _approve() =>
      _approveWith(() => _deps.pay(ref, _hub, _prepared!));

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_sending || _over,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop && !_over) _discardPrepared();
      },
      child: _VizorThemed(
        child: _over || _approving
            ? _AnswerStatus(
                end: _end,
                endedByApp: _endedByApp,
                appName: _appName,
                answerKey: const Key('zeconnect_answer'),
              )
            : Builder(builder: (context) => _review(context, _shownAppName)),
      ),
    );
  }

  Widget _review(BuildContext context, String appName) {
    final r = widget.request;
    final prepared = _prepared;
    return Scaffold(
      key: Key('zeconnect_review_${r.requestIdHex}'),
      // The send flow's own top bar (mobile_send_screen.dart, MobileTopNav.back).
      body: SafeArea(
        child: Column(children: [
          MobileTopNav.back(
            title: 'Review Send', // sendStepReviewSend (app_en.arb), as the send flow's
            onBack: () => Navigator.of(context).maybePop(),
          ),
          Expanded(child: SingleChildScrollView(
          child: SendReviewContentColumn(
            title: 'Review payment',
            children: [
              _note(
                context,
                '$appName asks you to pay, in one transaction:',
                align: TextAlign.center,
              ),
              ..._appNameClaim(context),
              // Before the proposal is made, the payments as the core checked
              // them; from then on, the ones the proposal pays. Approve needs
              // the proposal, so a memo is on screen before it can be paid.
              for (final (i, p)
                  in (prepared?.payments ??
                          [
                            for (final p in r.payments)
                              ReviewPayment(
                                address: p.address,
                                amountZat: p.amountZat,
                                label: p.label,
                                memo: p.memo,
                                message: p.message,
                                transparent: p.transparent,
                              ),
                          ])
                      .indexed)
                _payee(context, i, p, appName),
              if (_preparing)
                const _Working('Working out the fee…')
              else if (prepared != null)
                ReviewWrapCard(
                  children: [
                    _ReviewValueRow(
                      label: 'Network fee',
                      value: formatZec(prepared.feeZat),
                      valueKey: const Key('zeconnect_fee'),
                    ),
                    const ReviewWrapDivider(),
                    _ReviewValueRow(
                      label: 'Total',
                      value: formatZec(prepared.totalWithFeeZat),
                      valueKey: const Key('zeconnect_total'),
                    ),
                  ],
                )
              else
                ReviewNote(
                  'The test wallet cannot pay this request: ${cannotPayText(_cannot)}',
                  textKey: const Key('zeconnect_cannot'),
                ),
              if (!_preparing)
                _ReviewChoice(
                  declineKey: prepared != null
                      ? const Key('zeconnect_decline')
                      : const Key('zeconnect_not_built'),
                  declineLabel: prepared != null ? 'Decline' : 'Cancel payment',
                  onDecline: _sending
                      ? null
                      : prepared != null
                      ? _decline
                      : _notBuilt,
                  answerKey: prepared != null
                      ? const Key('zeconnect_approve')
                      : const Key('zeconnect_retry'),
                  answerLabel: prepared != null
                      ? 'Approve and send'
                      : 'Try again',
                  answerIconName: prepared != null ? AppIcons.plane : null,
                  onAnswer: _sending
                      ? null
                      : prepared != null
                      ? _approve
                      : _retry,
                ),
            ],
          ),
        )),
        ]),
      ),
    );
  }

  /// One payee as Vizor's send review shows a recipient: the amount, then
  /// who it goes to with the address shortened and the whole address one
  /// tap away. The label is the app's name for the payee, not verified:
  /// shown beside the address, never instead. Its memo and message follow
  /// whole.
  Widget _payee(
    BuildContext context,
    int i,
    ReviewPayment p,
    String appName,
  ) {
    final amount = formatZec(p.amountZat);
    final short = shortPayeeAddress(p.address);
    return Column(
      key: Key('zeconnect_payee_$i'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SendReviewInfoSection(
          amountText: amount,
          recipient: SendReviewAddressRecipient(address: p.address),
          amountRow: ReviewFitRow(
            label: 'Amount',
            value: amount,
            leading: const ReviewZecCoinImage(),
            oneLine: true,
          ),
          recipientRow: ReviewFitRow(
            label: 'To',
            value: p.label ?? short,
            leading: const ReviewInfoIconCircle(iconName: AppIcons.wallet),
            bottom: p.label == null ? null : '$short · named by $appName',
            actionLabel: 'Show full address',
            actionKey: Key('zeconnect_full_address_$i'),
            onAction: () => showMobileAddressVerifySheet(
              context,
              title: p.label ?? 'Payee ${i + 1}',
              address: p.address,
            ),
          ),
        ),
        if (p.transparent)
          ReviewNote(
            'Public: anyone can see this address and the amount on the Zcash '
            'chain.',
            textKey: Key('zeconnect_payee_public_$i'),
          ),
        for (final (label, text, key) in [
          (context.l10n.zeconnectMemoToPayee, p.memo, 'zeconnect_memo_$i'),
          (
            context.l10n.zeconnectMessageToPayer,
            p.message,
            'zeconnect_message_$i',
          ),
        ])
          if (text != null) ...[
            const SizedBox(height: AppSpacing.s),
            _WholeText(label: label, text: text, textKey: Key(key)),
          ],
      ],
    );
  }
}

/// [label] over the whole of [text], every line of it, selectable.
class _WholeText extends StatelessWidget {
  const _WholeText({
    required this.label,
    required this.text,
    required this.textKey,
  });

  final String label;
  final String text;
  final Key textKey;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    // A text of spaces alone is still sent or received, and says so.
    final blank = text.trim().isEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: AppTypography.labelSmall.copyWith(
            color: colors.text.secondary,
          ),
        ),
        const SizedBox(height: AppSpacing.xxs),
        SelectableText(
          blank ? context.l10n.sendMemoWhitespaceOnly : text,
          key: textKey,
          style: AppTypography.bodyMediumStrong.copyWith(
            color: blank ? colors.text.muted : colors.text.accent,
          ),
        ),
      ],
    );
  }
}

/// What became of a request, in Vizor's transaction status screen: sending,
/// then the answer the app was given, or how the request ended first. [end]
/// null while sending.
class _AnswerStatus extends StatelessWidget {
  const _AnswerStatus({
    required this.end,
    required this.endedByApp,
    required this.appName,
    required this.answerKey,
  });

  final PayEnd? end;

  /// Which side ended the session, when one had.
  final bool endedByApp;
  final String? appName;
  final Key answerKey;

  /// The title, text and text key of a request that ended with no answer
  /// from here.
  (String, String, Key) _unanswered(AppLocalizations l10n, SigningBar? bar) =>
      switch (bar) {
        SigningBar.expired => (
          l10n.zeconnectRequestExpiredTitle,
          l10n.zeconnectRequestExpired,
          const Key('zeconnect_request_expired'),
        ),
        SigningBar.withdrawn => (
          l10n.zeconnectRequestWithdrawnTitle,
          appName == null
              ? l10n.zeconnectRequestWithdrawnUnnamed
              : l10n.zeconnectRequestWithdrawn(appName!),
          const Key('zeconnect_request_withdrawn'),
        ),
        SigningBar.ended => (
          l10n.zeconnectEndedTitle,
          endedByApp ? l10n.zeconnectEndedByApp : l10n.zeconnectEndedByWallet,
          const Key('zeconnect_session_ended'),
        ),
        SigningBar.answered || SigningBar.refused => (
          l10n.zeconnectRequestClosedTitle,
          l10n.zeconnectRequestAnswered,
          const Key('zeconnect_request_answered'),
        ),
        SigningBar.begun => (
          l10n.zeconnectRequestClosedTitle,
          l10n.zeconnectRequestMayBePaid,
          const Key('zeconnect_request_begun'),
        ),
        null => (
          l10n.zeconnectRequestClosedTitle,
          l10n.zeconnectRecordsUnreadable,
          const Key('zeconnect_records_unreadable'),
        ),
      };

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final end = this.end;
    final a = end?.answer;
    final unanswered = end != null && a == null
        ? _unanswered(l10n, end.bar)
        : null;
    final (phase, title) = switch (a) {
      null when unanswered != null => (
        MobileTransactionProgressPhase.failed,
        unanswered.$1,
      ),
      null => (MobileTransactionProgressPhase.inProgress, 'Sending...'),
      Broadcast() => (MobileTransactionProgressPhase.succeeded, 'Sent!'),
      BuiltUnsent() => (
        MobileTransactionProgressPhase.pending,
        'Not confirmed sent',
      ),
      NotBuilt() => (MobileTransactionProgressPhase.failed, 'Not sent'),
      Declined() => (MobileTransactionProgressPhase.failed, 'Declined'),
    };
    // The app bar carries the back button over the status screen's empty
    // top slot once there is an answer.
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        automaticallyImplyLeading: end != null,
      ),
      body: MobileTransactionProgressScreen(
        phase: phase,
        title: title,
        titleKey: const Key('zeconnect_status_title'),
        body: end == null
            ? 'Submitting your transaction to the network...'
            : a == null
            ? unanswered!.$2
            : end.told
            ? _answerText(a)
            : '${_answerText(a)}\n${l10n.zeconnectAppNotTold}',
        bodyKey: end == null
            ? null
            : unanswered?.$3 ?? answerKey,
        bodyMaxWidth: null,
        canPop: end != null,
        primaryActionKey: const Key('zeconnect_done'),
        primaryActionLabel: end == null ? null : 'Done',
        // Done ends at Vizor's home, as the send flow's does.
        onPrimaryAction: end == null
            ? null
            : () => _toHome(context),
      ),
    );
  }
}

/// Leaves a connected app's screens for Vizor's home. Screens pushed over
/// the router's pages (a review opened for a request) are closed first: at
/// /home already, `go('/home')` alone changes nothing.
void _toHome(BuildContext context) {
  final nav = Navigator.of(context);
  final router = GoRouter.maybeOf(context);
  if (router == null) {
    nav.maybePop();
    return;
  }
  nav.popUntil((r) => r.settings is Page);
  router.go('/home');
}

String _answerText(Answer a) => switch (a) {
  Broadcast(:final txid) => 'Sent. Transaction ${hexOf(txid)}',
  Declined() => 'Declined. Nothing was sent.',
  NotBuilt(:final reason) => 'Not sent: $reason',
  BuiltUnsent(:final txid, :final reason) =>
    'Built but not confirmed sent${txid == null ? '' : ' (${hexOf(txid)})'}. '
        "$reason Don't pay this again until Activity shows how it went.",
};

/// One swap payment request (§6.6), approved or declined on Vizor's
/// screen. The quote is taken when the screen opens, so what is shown is
/// what the deposit pays.
class ZeconnectSwapReviewScreen extends ConsumerStatefulWidget {
  const ZeconnectSwapReviewScreen({super.key, required this.request, this.deps});
  final IncomingSwapRequest request;

  /// Vizor's swap stack when null; fakes in tests.
  final SwapPayDeps? deps;

  @override
  ConsumerState<ZeconnectSwapReviewScreen> createState() =>
      _ZeconnectSwapReviewScreenState();
}

class _ZeconnectSwapReviewScreenState
    extends ConsumerState<ZeconnectSwapReviewScreen>
    with _ReviewedRequest {
  late final SwapPayDeps _deps = widget.deps ?? SwapPayDeps.of(ref);
  PreparedSwap? _prepared;
  bool _showTokenId = false;
  String? _cannot;
  bool _preparing = true;

  @override
  PendingRequest get _reviewed => widget.request;

  @override
  void initState() {
    super.initState();
    _openReview();
    if (!_over) _prepare();
  }

  @override
  void dispose() {
    _closeReview();
    super.dispose();
  }

  Future<void> _prepare() async {
    final (p, why) = await prepareSwap(
      deps: _deps,
      accountUuid: _hub.accountUuid,
      request: widget.request,
    );
    if (!mounted || _over) return;
    setState(() {
      _prepared = p;
      _cannot = why;
      _preparing = false;
    });
  }

  /// Prepares the request again, for coins that could not be spent yet.
  Future<void> _retry() async {
    if (_sending || _over || _preparing) return;
    setState(() {
      _preparing = true;
      _cannot = null;
    });
    await _prepare();
  }

  Future<void> _decline() async {
    setState(() => _sending = true);
    await _give(
      const Declined(),
      (a) => _hub.answerSwap(widget.request.requestId, a),
    );
  }

  Future<void> _notBuilt() async {
    setState(() => _sending = true);
    await _give(
      notBuilt(_cannot ?? 'The test wallet cannot pay this swap.'),
      (a) => _hub.answerSwap(widget.request.requestId, a),
    );
  }

  Future<void> _approve() => _approveWith(
    () => paySwapAndAnswer(deps: _deps, hub: _hub, p: _prepared!),
  );

  /// The CAIP-10 [recipient] with its escapes decoded, as the provider pays
  /// it, when every decoded character is printable ASCII; else as written,
  /// so a decoded character cannot change how the line reads.
  static String _shownRecipient(String recipient) {
    final decoded = caipDecoded(recipient);
    return decoded != null &&
            decoded.codeUnits.every((c) => c >= 0x21 && c <= 0x7E)
        ? decoded
        : recipient;
  }

  /// A label over its whole value, selectable: swap addresses are shown in
  /// full.
  Widget _row(String label, String value, {Key? key}) => ListTile(
    key: key,
    dense: true,
    contentPadding: const EdgeInsets.symmetric(horizontal: AppSpacing.xxs),
    title: Text(label),
    subtitle: SelectableText(value),
  );

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_sending || _over,
      child: _VizorThemed(
        child: _over || _approving
            ? _AnswerStatus(
                end: _end,
                endedByApp: _endedByApp,
                appName: _appName,
                answerKey: const Key('zeconnect_swap_answer'),
              )
            : Builder(builder: (context) => _review(context, _shownAppName)),
      ),
    );
  }

  Widget _review(BuildContext context, String appName) {
    final s = widget.request.payment;
    final p = _prepared;
    return Scaffold(
      key: Key('zeconnect_swap_review_${widget.request.requestIdHex}'),
      // The send flow's own top bar (mobile_send_screen.dart, MobileTopNav.back).
      body: SafeArea(
        child: Column(children: [
          MobileTopNav.back(
            title: 'Review Send', // sendStepReviewSend (app_en.arb), as the send flow's
            onBack: () => Navigator.of(context).maybePop(),
          ),
          Expanded(child: SingleChildScrollView(
          child: SendReviewContentColumn(
            title: 'Review swap payment',
            children: [
              _note(
                context,
                '$appName asks you to pay ${s.label.isEmpty ? 'someone' : s.label} '
                'in another asset, through a swap.',
                align: TextAlign.center,
              ),
              ..._appNameClaim(context),
              ReviewWrapCard(
                children: [
                  // The label is the app's claim: shown beside the
                  // recipient, never instead of it (§6.6 rule 4).
                  if (s.label.isNotEmpty)
                    _row('Named by $appName', s.label,
                        key: const Key('zeconnect_swap_label')),
                  _row('Recipient', _shownRecipient(s.recipient),
                      key: const Key('zeconnect_swap_recipient')),
                  _row('You send', formatZec(s.zat),
                      key: const Key('zeconnect_swap_zat')),
                ],
              ),
              if (_preparing)
                const _Working('Getting a quote…')
              else if (p != null) ...[
                ReviewWrapCard(
                  children: [
                    _row('Provider', p.quote.providerLabel,
                        key: const Key('zeconnect_swap_provider')),
                    // Vizor's name for the asset the CAIP-19 identifier
                    // resolved to; the identifier itself one tap away
                    // (SWAP §2 rule 6).
                    _row('Paid in', swapAssetName(p.asset),
                        key: const Key('zeconnect_swap_asset_name')),
                    if (_showTokenId)
                      _row('Token id', s.asset,
                          key: const Key('zeconnect_swap_asset')),
                    Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: TextButton(
                        key: const Key('zeconnect_swap_token_id'),
                        onPressed: () =>
                            setState(() => _showTokenId = !_showTokenId),
                        child: Text(
                          _showTokenId ? 'Hide token id' : 'Show token id',
                        ),
                      ),
                    ),
                    _row(
                      'Recipient receives (quoted)',
                      '${p.quote.receiveEstimateText}, '
                          'at least ${p.quote.minimumReceiveText}',
                      key: const Key('zeconnect_swap_quoted'),
                    ),
                    // What the debt comes to, as the app says it (SWAP §2
                    // rule 6): a quote can deliver less.
                    if (s.owed.isNotEmpty)
                      _row(
                        context.l10n.zeconnectSwapOwed(appName),
                        '${s.owed} ${p.asset.symbol}',
                        key: const Key('zeconnect_swap_owed'),
                      ),
                    _row('Deposit address', p.deposit.depositAddress,
                        key: const Key('zeconnect_swap_deposit')),
                    _row('Refunds go to', p.refundAddress),
                    const ReviewWrapDivider(),
                    _row('Network fee', formatZec(p.feeZat),
                        key: const Key('zeconnect_swap_fee')),
                    _row('Total', formatZec(p.totalWithFeeZat)),
                  ],
                ),
                const ReviewNote(
                  'Public: the deposit to the provider is visible on the '
                  'Zcash chain, and the payout is visible on its own chain.',
                  textKey: Key('zeconnect_swap_public'),
                ),
              ] else
                ReviewNote(
                  'The test wallet cannot pay this swap: ${cannotPayText(_cannot)}',
                  textKey: const Key('zeconnect_swap_cannot'),
                ),
              if (!_preparing)
                _ReviewChoice(
                  declineKey: p != null
                      ? const Key('zeconnect_swap_decline')
                      : const Key('zeconnect_swap_not_built'),
                  declineLabel: p != null ? 'Decline' : 'Cancel payment',
                  onDecline: _sending
                      ? null
                      : p != null
                      ? _decline
                      : _notBuilt,
                  answerKey: p != null
                      ? const Key('zeconnect_swap_approve')
                      : const Key('zeconnect_swap_retry'),
                  answerLabel: p != null ? 'Approve and send' : 'Try again',
                  answerIconName: p != null ? AppIcons.plane : null,
                  onAnswer: _sending
                      ? null
                      : p != null
                      ? _approve
                      : _retry,
                ),
            ],
          ),
        )),
        ]),
      ),
    );
  }
}
