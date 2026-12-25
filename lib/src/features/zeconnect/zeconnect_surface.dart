/// Where a newly arrived zeconnect request may open its review screen by
/// itself, and where it waits.
library;

import '../payment_links/services/payment_link_entry_policy.dart';

/// Whether a request's review must wait at [matchedLocation]: the splash
/// and unlock routes (unlock owns the navigation after authentication),
/// the Payment Links screen (a gift card claim in progress), and every
/// location where an incoming gift card waits — onboarding, a live
/// ZIP-321 request card ([paymentRequestCardPresented]), and the send,
/// swap, pay, migration, signing and settings flows listed in
/// [paymentLinkEntryDeferredNoticeAtLocation].
bool zeconnectReviewBlockedAt(
  String matchedLocation, {
  required bool paymentRequestCardPresented,
}) =>
    matchedLocation == '/' ||
    matchedLocation == '/unlock' ||
    matchedLocation == '/payment-links' ||
    paymentLinkEntryBlockedAtLocation(
      matchedLocation,
      paymentRequestCardPresented: paymentRequestCardPresented,
    );
