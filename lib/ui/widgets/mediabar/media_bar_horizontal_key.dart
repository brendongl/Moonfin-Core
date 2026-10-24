/// What LEFT or RIGHT does on a focused media bar (the featured strip).
enum MediaBarHorizontalAction { previous, next, openNav, none }

/// Sipflix fork: LEFT on the featured strip opens the left nav, the same as
/// LEFT from the first card of a row.
///
/// Upstream made LEFT step back a slide and only reach the nav from the first
/// one. The strip auto-advances, so it was almost never on the first slide:
/// LEFT just changed slide (fleet 1.2.1, Onn 4K and Samplay Max), and after
/// BACK closed the nav it seemed to do nothing. RIGHT still cycles the slides,
/// and a strip that wraps around reaches all of them that way.
///
/// A strip that doesn't wrap (bookshelf) keeps LEFT for the previous slide,
/// since RIGHT alone could not get back, and opens the nav from its first.
MediaBarHorizontalAction mediaBarHorizontalAction({
  required bool physicalLeft,
  required bool rtl,
  required bool canOpenNav,
  required bool wraps,
  required int index,
  required int count,
}) {
  if (physicalLeft && !rtl && canOpenNav && wraps) {
    return MediaBarHorizontalAction.openNav;
  }
  final advances = physicalLeft == rtl;
  if (advances) {
    if (count > 1 && (wraps || index < count - 1)) {
      return MediaBarHorizontalAction.next;
    }
  } else if (index > 0) {
    return MediaBarHorizontalAction.previous;
  }
  if (physicalLeft && canOpenNav) return MediaBarHorizontalAction.openNav;
  return MediaBarHorizontalAction.none;
}
