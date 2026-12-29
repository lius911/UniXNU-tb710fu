#ifndef NW_CFG80211_SCAN_HOST_H
#define NW_CFG80211_SCAN_HOST_H

/* Host runtime test, cfg80211/scan.c only. The pinned cfg80211_find_elem()
 * passes NULL,0 as an empty match span. The host libc declares both memcmp
 * arguments nonnull, even for zero bytes. Provide storage for that empty
 * span only. Keep all nonempty comparisons on the checked libc path. */
#include "lx_pci.h"
#include <string.h>
static inline int nw_scan_host_compare(const void *data, const void *match, size_t length) {
  return memcmp(data, !match && !length ? "" : match, length);
}
#define memcmp(data, match, length) nw_scan_host_compare(data, match, length)
#endif
