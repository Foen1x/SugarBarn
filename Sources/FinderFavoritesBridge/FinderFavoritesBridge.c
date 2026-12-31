#include "FinderFavoritesBridge.h"

// The macOS SDK offers no replacement for editing Finder's Favorites list.
// Keep the deprecated calls and their diagnostics local to this compatibility layer.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

LSSharedFileListRef SBCreateFinderFavorites(void) {
    return LSSharedFileListCreate(NULL, kLSSharedFileListFavoriteItems, NULL);
}

CFArrayRef SBCopyFavoritesSnapshot(LSSharedFileListRef list) {
    return LSSharedFileListCopySnapshot(list, NULL);
}

LSSharedFileListItemRef SBFavoriteItem(CFTypeRef object) {
    if (CFGetTypeID(object) != LSSharedFileListItemGetTypeID()) return NULL;
    return (LSSharedFileListItemRef)object;
}

CFURLRef SBCopyFavoriteURL(LSSharedFileListItemRef item) {
    return LSSharedFileListItemCopyResolvedURL(item, 0, NULL);
}

CFStringRef SBCopyFavoriteName(LSSharedFileListItemRef item) {
    return LSSharedFileListItemCopyDisplayName(item);
}

bool SBInsertFavorite(LSSharedFileListRef list, LSSharedFileListItemRef anchor, CFURLRef url, CFStringRef name) {
    LSSharedFileListItemRef item = LSSharedFileListInsertItemURL(list, anchor, name, NULL, url, NULL, NULL);
    if (!item) return false;
    CFRelease(item);
    return true;
}

bool SBRemoveFavorite(LSSharedFileListRef list, LSSharedFileListItemRef item) {
    return LSSharedFileListItemRemove(list, item) == noErr;
}

bool SBMoveFavorite(LSSharedFileListRef list, LSSharedFileListItemRef item, LSSharedFileListItemRef anchor) {
    return LSSharedFileListItemMove(list, item, anchor) == noErr;
}

#pragma clang diagnostic pop
