#include "LocalTorrent.h"

#include <libtorrent/alert_types.hpp>
#include <libtorrent/load_torrent.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/session.hpp>
#include <libtorrent/write_resume_data.hpp>

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstring>
#include <iterator>
#include <memory>
#include <string>
#include <vector>
#ifdef _WIN32
#include <filesystem>
#endif

namespace lt = libtorrent;

namespace {
constexpr auto metadata_limit = 4 * 1024 * 1024;
constexpr auto piece_limit = 16 * 1024 * 1024;
constexpr auto file_limit = std::int64_t{64} * 1024 * 1024 * 1024;
constexpr auto file_count_limit = 2048;
constexpr auto read_limit = 256 * 1024;
constexpr auto look_ahead_limit = 2 * 1024 * 1024;
constexpr auto request_limit = 16;
constexpr auto look_ahead_pieces = 4;
constexpr auto cache_bytes = 16 * 1024 * 1024;
constexpr auto cache_max_slots = 4;
}

struct lite_torrent {
    explicit lite_torrent(lt::settings_pack settings) : session(std::move(settings)) {}

    struct cached_piece {
        lt::piece_index_t index;
        boost::shared_array<char> data;
        int size;
    };

    lt::session session;
    lt::torrent_handle handle;
    std::shared_ptr<const lt::torrent_info> info;
    std::atomic_bool cancelled{false};
    bool failed = false;
    bool storage_ready = false;
    int64_t file_offset = 0;
    int64_t file_size = 0;
    std::vector<lt::piece_index_t> urgent;
    std::vector<lt::piece_index_t> reading;
    std::vector<cached_piece> cache;
};

namespace {
size_t cache_slots(lite_torrent const &torrent)
{
    return static_cast<size_t>(std::min(cache_max_slots, cache_bytes / torrent.info->piece_length()));
}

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
    if (!scratch || (!params.info_hashes.has_v1() && !params.info_hashes.has_v2() && !params.ti))
        return {};
#ifdef _WIN32
    if (!std::filesystem::path(scratch).is_absolute()) return {};
#else
    if (scratch[0] != '/') return {};
#endif
    if (params.ti && !eligible_layout(*params.ti)) return {};

    lt::settings_pack settings;
    settings.set_bool(lt::settings_pack::enable_lsd, false);
    settings.set_bool(lt::settings_pack::enable_upnp, false);
    settings.set_bool(lt::settings_pack::enable_natpmp, false);
    settings.set_bool(lt::settings_pack::enable_incoming_tcp, false);
    settings.set_bool(lt::settings_pack::enable_incoming_utp, false);
    settings.set_bool(lt::settings_pack::ssrf_mitigation, true);
    settings.set_int(lt::settings_pack::connections_limit, 35);
    settings.set_bool(lt::settings_pack::enable_dht, true);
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
    // Do not let magnet `so` override the user's eventual file selection,
    // nor let embedded peer/bootstrap addresses initiate direct connections.
    params.file_priorities.clear();
    params.peers.clear();
    params.dht_nodes.clear();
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
        if (lt::alert_cast<lt::file_prio_alert>(alert)) torrent.storage_ready = true;
        auto const *read = lt::alert_cast<lt::read_piece_alert>(alert);
        if (!read) continue;
        auto const pending = std::find(torrent.reading.begin(), torrent.reading.end(), read->piece);
        if (pending == torrent.reading.end()) continue;
        torrent.reading.erase(pending);
        if (!read->error && read->buffer && read->size > 0 && read->size <= piece_limit) {
            if (torrent.cache.size() >= cache_slots(torrent)) torrent.cache.erase(torrent.cache.begin());
            torrent.cache.push_back({read->piece, read->buffer, read->size});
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
    if (name.size() < 4 || name.size() > 1023) return false;
    auto const dot = name.rfind('.');
    if (dot == lt::string_view::npos || dot + 1 >= name.size()) return false;
    std::string ext(name.substr(dot));
    for (auto &c : ext) {
        if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    }
    return ext == ".mp4" || ext == ".m4v" || ext == ".mov"
        || ext == ".mkv" || ext == ".avi" || ext == ".webm"
        || ext == ".ts" || ext == ".m2ts" || ext == ".flv"
        || ext == ".wmv" || ext == ".mpg" || ext == ".mpeg"
        || ext == ".3gp";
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
        lt::load_torrent_limits limits;
        limits.max_buffer_size = metadata_limit;
        auto params = lt::load_torrent_buffer({static_cast<char const *>(data), static_cast<ptrdiff_t>(size)}, error, limits);
        return error ? nullptr : open(std::move(params), scratch).release();
    } catch (...) { return nullptr; }
}

extern "C" lite_torrent *lite_torrent_cached_magnet(const char *uri, const void *data, size_t size, const char *scratch)
{
    try {
        if (!uri || std::strlen(uri) > 8192 || !data || size == 0 || size > metadata_limit) return nullptr;
        lt::error_code error;
        auto params = lt::parse_magnet_uri(uri, error);
        if (error) return nullptr;
        lt::load_torrent_limits limits;
        limits.max_buffer_size = metadata_limit;
        auto cached = lt::load_torrent_buffer({static_cast<char const *>(data), static_cast<ptrdiff_t>(size)}, error, limits);
        if (error || !cached.ti
            || (params.info_hashes.has_v1() && params.info_hashes.v1 != cached.info_hashes.v1)
            || (params.info_hashes.has_v2() && params.info_hashes.v2 != cached.info_hashes.v2)) return nullptr;
        params.ti = std::move(cached.ti);
        params.info_hashes = cached.info_hashes;
        return open(std::move(params), scratch).release();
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

extern "C" int32_t lite_torrent_peer_count(lite_torrent *torrent)
{
    try {
        if (!torrent || torrent->failed || torrent->cancelled) return -1;
        return torrent->handle.status({}).num_peers;
    } catch (...) { return -1; }
}

extern "C" int32_t lite_torrent_known_peer_count(lite_torrent *torrent)
{
    try {
        if (!torrent || torrent->failed || torrent->cancelled) return -1;
        return torrent->handle.status({}).list_peers;
    } catch (...) { return -1; }
}

extern "C" int32_t lite_torrent_copy_metadata(lite_torrent *torrent, void *out, size_t capacity)
{
    try {
        if (!torrent || !torrent->info || torrent->failed || torrent->cancelled) return -1;
        lt::add_torrent_params params;
        params.ti = std::make_shared<lt::torrent_info>(*torrent->info);
        params.info_hashes = params.ti->info_hashes();
        auto metadata = lt::write_torrent_file_buf(params, lt::write_flags::allow_missing_piece_layer);
        if (metadata.empty() || metadata.size() > metadata_limit) return -1;
        if (out && capacity >= metadata.size()) std::memcpy(out, metadata.data(), metadata.size());
        return static_cast<int32_t>(metadata.size());
    } catch (...) { return -1; }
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

extern "C" int32_t lite_torrent_prioritize(lite_torrent *torrent, const int64_t *offsets, size_t count)
{
    try {
        if (!torrent || torrent->file_size == 0 || count > request_limit || (count && !offsets)) return -1;
        if (torrent->cancelled) return -3;
        collect(*torrent);
        if (torrent->failed) return -1;
        if (!torrent->storage_ready) return 0;

        auto const length = torrent->info->piece_length();
        auto const last = (torrent->file_offset + torrent->file_size - 1) / length;
        // Deduplicate simultaneous reads in a piece, then add a small forward
        // window for the foreground read, never crossing out of the file.
        std::array<lt::piece_index_t, request_limit + look_ahead_pieces> desired{};
        size_t used = 0;
        auto append = [&](int64_t piece) {
            auto const index = lt::piece_index_t(static_cast<int>(piece));
            if (std::find(desired.begin(), desired.begin() + used, index) == desired.begin() + used)
                desired[used++] = index;
        };
        for (size_t i = 0; i < count; ++i) {
            if (offsets[i] < 0 || offsets[i] >= torrent->file_size) continue;
            append((torrent->file_offset + offsets[i]) / length);
        }
        if (used) {
            auto const first = static_cast<int>(desired[0]);
            for (int i = 1; i <= std::min(look_ahead_pieces, look_ahead_limit / length) && first + i <= last; ++i)
                append(first + i);
        }
        if (used == torrent->urgent.size() && std::equal(desired.begin(), desired.begin() + used, torrent->urgent.begin()))
            return 0;
        // A disjoint seek clears the old window before prioritizing new
        // pieces, so libtorrent can cancel outstanding non-urgent requests.
        auto retained = [&](lt::piece_index_t piece) {
            return std::find(desired.begin(), desired.begin() + used, piece) != desired.begin() + used;
        };
        if (std::none_of(torrent->urgent.begin(), torrent->urgent.end(), retained)) {
            if (!torrent->urgent.empty()) torrent->handle.clear_piece_deadlines();
        } else {
            for (auto piece : torrent->urgent)
                if (!retained(piece)) torrent->handle.reset_piece_deadline(piece);
        }
        for (size_t i = 0; i < used; ++i) {
            if (i >= torrent->urgent.size() || torrent->urgent[i] != desired[i])
                torrent->handle.set_piece_deadline(desired[i], static_cast<int>(i) * 100);
        }
        torrent->urgent.assign(desired.begin(), desired.begin() + used);
        return 0;
    } catch (...) { return -1; }
}

static int32_t poll(lite_torrent *torrent, int64_t offset, void *buffer, int32_t capacity)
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
        if (torrent->cancelled) return -3;
        if (torrent->failed) return -1;
        if (!torrent->storage_ready) return -2;
        auto &cache = torrent->cache;
        auto const found = std::find_if(cache.begin(), cache.end(), [=](auto const &entry) { return entry.index == piece; });
        if (found == cache.end()) {
            // Separate download scheduling from verified reads. In particular,
            // cancelling a deadline won't generate an ambiguous read alert.
            if (torrent->reading.size() < cache_slots(*torrent)
                && std::find(torrent->reading.begin(), torrent->reading.end(), piece) == torrent->reading.end()
                && torrent->handle.have_piece(piece)) {
                torrent->reading.push_back(piece);
                torrent->handle.read_piece(piece);
            }
            return -2;
        }
        if (at >= static_cast<size_t>(found->size)) return -1;
        auto const size = std::min<int64_t>({capacity, read_limit, torrent->file_size - offset,
                                            found->size - static_cast<int64_t>(at)});
        std::memcpy(buffer, found->data.get() + at, static_cast<size_t>(size));
        std::rotate(found, std::next(found), cache.end()); // LRU: keep overlapping requests cheap.
        return static_cast<int32_t>(size);
    } catch (...) { return -1; }
}

extern "C" int32_t lite_torrent_read(lite_torrent *torrent, int64_t offset, void *buffer, int32_t capacity)
{
#ifndef LITE_TORRENT_FIXTURE
    return poll(torrent, offset, buffer, capacity);
#else
    try {
        auto const deadline = std::chrono::steady_clock::now() + std::chrono::seconds(1);
        do {
            auto const prioritized = lite_torrent_prioritize(torrent, &offset, 1);
            if (prioritized < 0) return prioritized;
            auto const bytes = poll(torrent, offset, buffer, capacity);
            if (bytes != -2) return bytes;
            torrent->session.wait_for_alert(std::chrono::milliseconds(50));
        } while (std::chrono::steady_clock::now() < deadline);
        return torrent->cancelled ? -3 : -2;
    } catch (...) { return -1; }
#endif
}

#ifdef LITE_TORRENT_FIXTURE
extern "C" int32_t lite_torrent_fixture_poll(lite_torrent *torrent, int64_t offset, void *buffer, int32_t capacity)
{
    return poll(torrent, offset, buffer, capacity);
}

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
