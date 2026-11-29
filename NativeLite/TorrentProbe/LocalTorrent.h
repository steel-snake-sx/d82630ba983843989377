#ifndef ILAMPA_LITE_LOCAL_TORRENT_H
#define ILAMPA_LITE_LOCAL_TORRENT_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct lite_torrent lite_torrent;

// Except for cancel, callers serialize all operations on the same session.
// The caller owns an empty private scratch directory and removes it after close.
lite_torrent *lite_torrent_magnet(const char *uri, const char *scratch);
lite_torrent *lite_torrent_cached_magnet(const char *uri, const void *data, size_t size, const char *scratch);
lite_torrent *lite_torrent_metainfo(const void *data, size_t size, const char *scratch);
void lite_torrent_cancel(lite_torrent *torrent);
void lite_torrent_close(lite_torrent *torrent);

// Zero means metadata is still arriving. Negative results are errors.
int32_t lite_torrent_file_count(lite_torrent *torrent);
// Snapshot of native discovery, without reporting tracker links or peer addresses.
int32_t lite_torrent_peer_count(lite_torrent *torrent);
int32_t lite_torrent_known_peer_count(lite_torrent *torrent);
// Copy verified metainfo (no trackers/web seeds), or return the required buffer size.
int32_t lite_torrent_copy_metadata(lite_torrent *torrent, void *out, size_t capacity);
// Returns 1 for an eligible A/V file, 0 for an unsupported file, or -1 on error.
int32_t lite_torrent_file(lite_torrent *torrent, int32_t index, char *name, size_t capacity, int64_t *size);
// Writes relative path inside the torrent (e.g. "Season 1/01.mkv"); returns 1, 0, or -1 like lite_torrent_file.
int32_t lite_torrent_file_path(lite_torrent *torrent, int32_t index, char *path, size_t capacity);
int32_t lite_torrent_select(lite_torrent *torrent, int32_t index);
// Reports selected-file byte progress (piece-verified), payload download rate (bytes/s), and 1 when all pieces of the file are complete.
int32_t lite_torrent_download_status(lite_torrent *torrent, int64_t *done_bytes, int64_t *total_bytes, int32_t *download_rate, int32_t *is_complete);
// Writes relative path of the selected file inside `scratch` on success (0), or -1 on error.
int32_t lite_torrent_selected_file_path(lite_torrent *torrent, char *path, size_t capacity);

// Prefer the requested file-relative offsets in this order, with bounded
// read-ahead for the first one. An empty list clears the urgency window.
int32_t lite_torrent_prioritize(lite_torrent *torrent, const int64_t *offsets, size_t count);

// Reads verified bytes without waiting for a peer or a disk-read alert.
// Returns bytes read, 0 for EOF, -1 for failure, -2 if bytes are pending,
// or -3 if cancelled. Short reads at piece boundaries are normal.
// The standalone fixture build's legacy wrapper waits up to one second.
int32_t lite_torrent_read(lite_torrent *torrent, int64_t offset, void *buffer, int32_t capacity);

#ifdef LITE_TORRENT_FIXTURE
// Same non-waiting read path as the app, for testing explicit priorities.
int32_t lite_torrent_fixture_poll(lite_torrent *torrent, int64_t offset, void *buffer, int32_t capacity);
int32_t lite_torrent_fixture_connect(lite_torrent *torrent, uint16_t port);
int64_t lite_torrent_fixture_downloaded(lite_torrent *torrent);
#endif

#ifdef __cplusplus
}
#endif

#endif
