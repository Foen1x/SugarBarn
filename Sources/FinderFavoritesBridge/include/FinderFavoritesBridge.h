#pragma once

#include <CoreServices/CoreServices.h>
#include <stdbool.h>

CF_ASSUME_NONNULL_BEGIN

CF_RETURNS_RETAINED LSSharedFileListRef _Nullable SBCreateFinderFavorites(void);
CF_RETURNS_RETAINED CFArrayRef _Nullable SBCopyFavoritesSnapshot(LSSharedFileListRef list);
CF_RETURNS_NOT_RETAINED LSSharedFileListItemRef _Nullable SBFavoriteItem(CFTypeRef object);
CF_RETURNS_RETAINED CFURLRef _Nullable SBCopyFavoriteURL(LSSharedFileListItemRef item);
CF_RETURNS_RETAINED CFStringRef _Nullable SBCopyFavoriteName(LSSharedFileListItemRef item);

bool SBInsertFavorite(LSSharedFileListRef list, LSSharedFileListItemRef anchor,
                      CFURLRef url, CFStringRef _Nullable name);
bool SBRemoveFavorite(LSSharedFileListRef list, LSSharedFileListItemRef item);
bool SBMoveFavorite(LSSharedFileListRef list, LSSharedFileListItemRef item, LSSharedFileListItemRef anchor);

CF_ASSUME_NONNULL_END
