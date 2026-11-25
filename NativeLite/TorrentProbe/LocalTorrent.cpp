#include "LocalTorrent.h"

#include <libtorrent/alert_types.hpp>
#include <libtorrent/load_torrent.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/session.hpp>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstring>
#include <memory>
#include <optional>
#include <string>
#include <vector>

namespace lt = libtorrent;

namespace {
constexpr auto metadata_limit = 2 * 1024 * 1024;
constexpr auto piece_limit = 16 * 1024 * 1024;
constexpr auto file_limit = std::int64_t{8} * 1024 * 1024 * 1024;
constexpr auto file_count_limit = 2048;
constexpr auto read_limit = 256 * 1024;
}

struct lite_torrent {
    explicit lite_torrent(lt::settings_pack settings) : session(std::move(settings)) {}

    lt::session session;
    lt::torrent_handle handle;
    std::shared_ptr<const lt::torrent_info> info;
    std::atomic_bool cancelled{false};
    bool failed = false;
    int64_t file_offset = 0;
    int64_t file_size = 0;
    std::optional<lt::piece_index_t> pending;
    std::optional<lt::piece_index_t> cached_piece;
    std::vector<char> cache;
};

namespace {
bool eligible_layout(lt::torrent_info const &info)
{
    auto const &files = info.layout();
    if (info.piece_length() <= 0 || info.piece_length() > piece_limit
        || files.num_files() <= 0 || files.num_files() > file_count_limit) return false;
    for (int index = 0; index < files.num_files(); ++index)
        if (files.file_flags(lt::file_index_t(index)) & lt::file_storage::flag_symlink) return false;
    return true;
}

std::unique_ptr<lite_torrent> open(lt::add_torrent_params params, const char *scratch)
{
    if (!scratch || scratch[0] != '/' || (!params.info_hashes.has_v1() && !params.info_hashes.has_v2() && !params.ti))
        return {};
    if (params.ti && !eligible_layout(*params.ti)) return {};

    lt::settings_pack settings;
    settings.set_bool(lt::settings_pack::enable_lsd, false);
    settings.set_bool(lt::settings_pack::enable_upnp, false);
    settings.set_bool(lt::settings_pack::enable_natpmp, false);
    settings.set_bool(lt::settings_pack::enable_incoming_tcp, false);
    settings.set_bool(lt::settings_pack::enable_incoming_utp, false);
    settings.set_bool(lt::settings_pack::ssrf_mitigation, true);
    settings.set_int(lt::settings_pack::connections_limit, 35);
    settings.set_int(lt::settings_pack::upload_rate_limit, 512 * 1024);
    settings.set_int(lt::settings_pack::max_metadata_size, metadata_limit);
    auto const alerts = lt::alert_category::error | lt::alert_category::storage;
    settings.set_int(lt::settings_pack::alert_mask, static_cast<int>(static_cast<std::uint32_t>(alerts)));
    #ifdef LITE_TORRENT_FIXTURE
    settings.set_bool(lt::settings_pack::enable_dht, false);
    settings.set_str(lt::settings_pack::listen_interfaces, "127.0.0.1:0");
    settings.set_str(lt::settings_pack::outgoing_interfaces, "127.0.0.1");
    #endif

    params.save_path = scratch;
    params.storage_mode = lt::storage_mode_sparse;
    params.flags &= ~(lt::torrent_flags::paused | lt::torrent_flags::auto_managed);
    params.flags |= lt::torrent_flags::default_dont_download | lt::torrent_flags::override_web_seeds;
    params.url_seeds.clear();
    params.http_seeds.clear();

    auto result = std::make_unique<lite_torrent>(std::move(settings));
    lt::error_code error;
    result->handle = result->session.add_torrent(std::move(params), error);
    if (error || !result->handle.is_valid()) return {};
    return result;
}

void collect(lite_torrent &torrent)
{
    std::vector<lt::alert *> alerts;
    torrent.session.pop_alerts(&alerts);
    for (const auto *alert : alerts) {
        if (lt::alert_cast<lt::torrent_error_alert>(alert) || lt::alert_cast<lt::file_error_alert>(alert)) {
            torrent.failed = true;
        }
        auto const *read = lt::alert_cast<lt::read_piece_alert>(alert);
        if (!read || !torrent.pending || *torrent.pending != read->piece) continue;
        torrent.pending.reset();
        if (!read->error && read->buffer && read->size > 0 && read->size <= piece_limit) {
            torrent.cache.assign(read->buffer.get(), read->buffer.get() + read->size);
            torrent.cached_piece = read->piece;
        }
    }
}

int count(lite_torrent &torrent)
{
    collect(torrent);
    if (torrent.failed || torrent.cancelled) return -1;
    if (!torrent.info) {
        torrent.info = torrent.handle.torrent_file();
        if (torrent.info && !eligible_layout(*torrent.info)) {
            torrent.failed = true;
            torrent.handle.pause();
            return -1;
        }
    }
    if (!torrent.info) return 0;
    return torrent.info->layout().num_files();
}

bool supported(lt::file_storage const &files, lt::file_index_t index)
{
    if (files.file_flags(index) & (lt::file_storage::flag_pad_file | lt::file_storage::flag_symlink)) return false;
    if (files.file_size(index) <= 0 || files.file_size(index) > file_limit) return false;
    auto const name = files.file_name(index);
    if (name.size() < 5 || name.size() > 1023) return false;
    std::string ext(name.end() - 4, name.end());
    for (auto &c : ext) {
        if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    }
    return ext == ".mp4" || ext == ".m4v" || ext == ".mov";
}
}

extern "C" lite_torrent *lite_torrent_magnet(const char *uri, const char *scratch)
{
    try {
        if (!uri || std::strlen(uri) > 8192) return nullptr;
        lt::error_code error;
        auto params = lt::parse_magnet_uri(uri, error);
        return error ? nullptr : open(std::move(params), scratch).release();
    } catch (...) { return nullptr; }
}

extern "C" lite_torrent *lite_torrent_metainfo(const void *data, size_t size, const char *scratch)
{
    try {
        if (!data || size == 0 || size > metadata_limit) return nullptr;
        lt::error_code error;
        auto params = lt::load_torrent_buffer({static_cast<char const *>(data), static_cast<ptrdiff_t>(size)}, error, {});
        return error ? nullptr : open(std::move(params), scratch).release();
    } catch (...) { return nullptr; }
}

extern "C" void lite_torrent_cancel(lite_torrent *torrent)
{
    if (torrent) torrent->cancelled = true;
}

extern "C" void lite_torrent_close(lite_torrent *torrent)
{
    delete torrent;
}

extern "C" int32_t lite_torrent_file_count(lite_torrent *torrent)
{
    try { return torrent ? count(*torrent) : -1; }
    catch (...) { return -1; }
}

extern "C" int32_t lite_torrent_file(lite_torrent *torrent, int32_t index, char *name, size_t capacity, int64_t *size)
{
    try {
        if (!torrent || !name || !size || index < 0 || index >= count(*torrent)) return -1;
        auto const &files = torrent->info->layout();
        auto const file = lt::file_index_t(index);
        if (!supported(files, file)) return 0;
        auto const leaf = files.file_name(file);
        if (capacity <= leaf.size()) return -1;
        std::memcpy(name, leaf.data(), leaf.size());
        name[leaf.size()] = '\0';
        *size = files.file_size(file);
        return 1;
    } catch (...) { return -1; }
}

extern "C" int32_t lite_torrent_select(lite_torrent *torrent, int32_t index)
{
    try {
        if (!torrent || torrent->file_size != 0 || index < 0 || index >= count(*torrent)) return -1;
        auto const &files = torrent->info->layout();
        auto const file = lt::file_index_t(index);
        if (!supported(files, file)) return -1;
        std::vector<lt::download_priority_t> priorities(files.num_files(), lt::dont_download);
        priorities[index] = lt::default_priority;
        torrent->handle.prioritize_files(priorities);
        torrent->file_offset = files.file_offset(file);
        torrent->file_size = files.file_size(file);
        return 0;
    } catch (...) { return -1; }
}

extern "C" int32_t lite_torrent_read(lite_torrent *torrent, int64_t offset, void *buffer, int32_t capacity)
{
    try {
        if (!torrent || !buffer || capacity <= 0 || offset < 0 || torrent->file_size == 0) return -1;
        if (torrent->cancelled) return -3;
        if (offset >= torrent->file_size) return 0;
        auto const absolute = torrent->file_offset + offset;
        auto const length = torrent->info->piece_length();
        auto const index = absolute / length;
        if (index < 0 || index >= torrent->info->num_pieces()) return -1;
        auto const piece = lt::piece_index_t(static_cast<int>(index));
        auto const at = static_cast<size_t>(absolute % length);

        collect(*torrent);
        if (torrent->cached_piece != piece && torrent->pending != piece) {
            torrent->handle.clear_piece_deadlines();
            torrent->pending = piece;
            torrent->handle.set_piece_deadline(piece, 0, lt::torrent_handle::alert_when_available);
        }
        auto const deadline = std::chrono::steady_clock::now() + std::chrono::seconds(1);
        while (torrent->cached_piece != piece && torrent->pending == piece && !torrent->failed && !torrent->cancelled
               && std::chrono::steady_clock::now() < deadline) {
            torrent->session.wait_for_alert(std::chrono::milliseconds(100));
            collect(*torrent);
        }
        if (torrent->cancelled) return -3;
        if (torrent->failed) return -1;
        if (torrent->cached_piece != piece) return -2;
        if (at >= torrent->cache.size()) return -1;
        auto const size = std::min<int64_t>({capacity, read_limit, torrent->file_size - offset,
                                           static_cast<int64_t>(torrent->cache.size() - at)});
        std::memcpy(buffer, torrent->cache.data() + at, static_cast<size_t>(size));
        return static_cast<int32_t>(size);
    } catch (...) { return -1; }
}

#ifdef LITE_TORRENT_FIXTURE
extern "C" int32_t lite_torrent_fixture_connect(lite_torrent *torrent, uint16_t port)
{
    try {
        if (!torrent || !port) return -1;
        torrent->handle.connect_peer(lt::tcp::endpoint(lt::make_address("127.0.0.1"), port));
        return 0;
    } catch (...) { return -1; }
}

extern "C" int64_t lite_torrent_fixture_downloaded(lite_torrent *torrent)
{
    try { return torrent ? torrent->handle.status().total_wanted_done : -1; }
    catch (...) { return -1; }
}
#endif
