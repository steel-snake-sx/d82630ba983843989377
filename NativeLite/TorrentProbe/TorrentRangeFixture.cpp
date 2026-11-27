// Standalone regression fixture. Link with LocalTorrent.cpp and the pinned
// libtorrent using LITE_TORRENT_FIXTURE; pass a new absolute scratch directory.
// All data is generated locally and the only peer binds to loopback.
#include "LocalTorrent.h"

#include <libtorrent/create_torrent.hpp>
#include <libtorrent/load_torrent.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/peer_class.hpp>
#include <libtorrent/session.hpp>

#include <array>
#include <chrono>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <memory>
#include <stdexcept>
#include <string>
#include <thread>

namespace lt = libtorrent;
namespace fs = std::filesystem;
using namespace std::chrono_literals;
using Client = std::unique_ptr<lite_torrent, decltype(&lite_torrent_close)>;

namespace {
constexpr int piece = 32 * 1024;
constexpr int prefix = 73;
constexpr int video = 12 * 1024 * 1024;
constexpr int seek = video - piece * 4;

void check(bool condition, char const *message)
{
    if (!condition) throw std::runtime_error(message);
}

unsigned char value(int64_t position)
{
    return static_cast<unsigned char>((position * 23 + position / 97 + position / 32768) & 255);
}

void write(fs::path const &path, int size)
{
    std::ofstream file(path, std::ios::binary);
    for (int i = 0; i < size; ++i) file.put(static_cast<char>(value(i)));
    check(bool(file), "generate local fixture bytes");
}

bool read(lite_torrent *client, int64_t offset, int expected)
{
    std::array<unsigned char, 4096> data{};
    auto const count = lite_torrent_fixture_poll(client, offset, data.data(), static_cast<int32_t>(data.size()));
    if (count == -2) return false;
    check(count == expected, "poll length");
    for (int32_t i = 0; i < count; ++i) check(data[i] == value(offset + i), "verified file-relative bytes");
    return true;
}

void exercise(lite_torrent *client, uint16_t port, bool from_magnet)
{
    check(client != nullptr, "open client");
    if (from_magnet) check(lite_torrent_fixture_connect(client, port) == 0, "connect for magnet metadata");
    auto deadline = std::chrono::steady_clock::now() + 25s;
    int files = 0;
    while ((files = lite_torrent_file_count(client)) == 0 && std::chrono::steady_clock::now() < deadline)
        std::this_thread::sleep_for(20ms);
    check(files == 3, from_magnet ? "magnet metadata" : "direct metainfo");
    std::array<char, 1024> name{};
    int64_t size = 0;
    check(lite_torrent_file(client, 0, name.data(), name.size(), &size) == 0, "skip non-video index");
    check(lite_torrent_file(client, 1, name.data(), name.size(), &size) == 1 && size == video, "exact video index");
    check(lite_torrent_select(client, 1) == 0, "select video");
    if (!from_magnet) check(lite_torrent_fixture_connect(client, port) == 0, "connect for direct metainfo");

    bool head = false;
    bool tail = false;
    bool jumped = false;
    deadline = std::chrono::steady_clock::now() + 25s;
    while (!(head && tail) && std::chrono::steady_clock::now() < deadline) {
        std::array<int64_t, 2> const offsets{head ? -1 : 0, tail ? -1 : video - 57};
        check(lite_torrent_prioritize(client, offsets.data(), offsets.size()) == 0, "prioritize concurrent ranges");
        if (!head) head = read(client, 0, 4096);
        if (!tail) tail = read(client, video - 57, 57);
        std::this_thread::sleep_for(20ms);
    }
    check(head && tail, "concurrent head and EOF range progress");
    auto const downloaded = lite_torrent_fixture_downloaded(client);
    check(downloaded > 0 && downloaded < video, "stream without waiting for full file");
    deadline = std::chrono::steady_clock::now() + 25s;
    while (!jumped && std::chrono::steady_clock::now() < deadline) {
        int64_t const target = seek;
        check(lite_torrent_prioritize(client, &target, 1) == 0, "rebase the urgency window after a seek");
        jumped = read(client, target, 4096);
        std::this_thread::sleep_for(20ms);
    }
    check(jumped, "verified seek result");
    check(read(client, video, 0), "exact EOF");
    check(lite_torrent_prioritize(client, nullptr, 0) == 0, "clear window when all requests cancel");
    lite_torrent_cancel(client);
    check(lite_torrent_prioritize(client, nullptr, 0) == -3, "stop prioritizing after cancel");
    check(lite_torrent_fixture_poll(client, 0, name.data(), 32) == -3, "stop delivering bytes after cancel");
}
}

int main(int argc, char **argv)
{
    if (argc != 2) return 2;
    try {
        auto const root = fs::absolute(argv[1]);
        auto const seed = root / "seed";
        auto const direct = root / "direct";
        auto const magnet = root / "magnet";
        check(fs::create_directory(root), "use an empty fixture directory");
        fs::create_directories(seed / "sample");
        fs::create_directory(direct);
        fs::create_directory(magnet);
        write(seed / "sample" / "00-prefix.txt", prefix);
        write(seed / "sample" / "01-video.mp4", video);
        write(seed / "sample" / "02-other.mov", piece);
        lt::create_torrent make({{"sample/00-prefix.txt", prefix}, {"sample/01-video.mp4", video},
                                 {"sample/02-other.mov", piece}}, piece, lt::create_torrent::v1_only);
        std::string const comment(3 * 1024 * 1024, 'x');
        make.set_comment(comment.c_str()); // More than the previous 2 MiB metainfo cap.
        lt::error_code error;
        lt::set_piece_hashes(make, seed.string(), error);
        check(!error, "hash generated contents");
        auto const bytes = make.generate_buf();
        auto params = lt::load_torrent_buffer(bytes, error, {});
        check(!error, "parse fixture metainfo");
        auto const uri = lt::make_magnet_uri(params) + "&so=2";
        params.save_path = seed.string();
        params.flags &= ~(lt::torrent_flags::auto_managed | lt::torrent_flags::paused);
        params.flags |= lt::torrent_flags::seed_mode;
        lt::settings_pack settings;
        settings.set_bool(lt::settings_pack::enable_dht, false);
        settings.set_bool(lt::settings_pack::enable_lsd, false);
        settings.set_bool(lt::settings_pack::enable_upnp, false);
        settings.set_bool(lt::settings_pack::enable_natpmp, false);
        settings.set_str(lt::settings_pack::listen_interfaces, "127.0.0.1:0");
        settings.set_str(lt::settings_pack::outgoing_interfaces, "127.0.0.1");
        lt::session seeder(std::move(settings));
        auto local = seeder.get_peer_class(lt::session::local_peer_class_id);
        local.upload_limit = 192 * 1024;
        seeder.set_peer_class(lt::session::local_peer_class_id, local);
        auto const handle = seeder.add_torrent(std::move(params), error);
        check(!error && handle.is_valid(), "start local seeder");
        auto port = seeder.listen_port();
        for (int i = 0; !port && i < 60; ++i) {
            std::this_thread::sleep_for(50ms);
            port = seeder.listen_port();
        }
        check(port != 0, "loopback listen port");
        {
            Client client(lite_torrent_metainfo(bytes.data(), bytes.size(), direct.string().c_str()), lite_torrent_close);
            exercise(client.get(), port, false);
        }
        {
            Client client(lite_torrent_magnet(uri.c_str(), magnet.string().c_str()), lite_torrent_close);
            exercise(client.get(), port, true);
        }
        for (int iteration = 0; iteration < 12; ++iteration) {
            auto const aborted = root / ("aborted-" + std::to_string(iteration));
            check(fs::create_directory(aborted), "make a fresh scratch directory");
            {
                Client client(lite_torrent_magnet(uri.c_str(), aborted.string().c_str()), lite_torrent_close);
                check(client != nullptr, "open a new session after stopping playback");
                check(lite_torrent_fixture_connect(client.get(), port) == 0, "start discovery before cancellation");
                lite_torrent_cancel(client.get());
                lite_torrent_cancel(client.get());
                check(lite_torrent_file_count(client.get()) == -1, "late metadata does not revive a cancelled session");
            }
            fs::remove_all(aborted);
            check(!fs::exists(aborted), "release native storage after repeated early cancellation");
        }
        fs::remove_all(direct);
        fs::remove_all(magnet);
        check(!fs::exists(direct) && !fs::exists(magnet), "clients release scratch for cleanup");
        std::puts("Loopback fixture passed: metainfo and magnet, concurrent verified head/EOF reads before completion, seek, and 12 cancelled sessions.");
        return 0;
    } catch (std::exception const &error) {
        std::fprintf(stderr, "Torrent range fixture: %s\n", error.what());
        return 1;
    }
}
