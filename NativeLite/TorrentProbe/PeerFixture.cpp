#include "LocalTorrent.h"

#include <libtorrent/create_torrent.hpp>
#include <libtorrent/load_torrent.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/peer_class.hpp>
#include <libtorrent/session.hpp>

#include <algorithm>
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

namespace {
constexpr int piece = 32 * 1024;
constexpr int prefix_size = 257;
constexpr int video_size = 4 * 1024 * 1024;
using Session = std::unique_ptr<lite_torrent, decltype(&lite_torrent_close)>;

void expect(bool condition, const char *message)
{
    if (!condition) throw std::runtime_error(message);
}

unsigned char byte_at(std::int64_t position)
{
    auto const n = static_cast<std::uint64_t>(position);
    return static_cast<unsigned char>((n * 37 + (n >> 7) + (n >> 15) * 71 + 123) & 255);
}

void seed_file(fs::path const &path, int size)
{
    std::ofstream output(path, std::ios::binary);
    for (int i = 0; i < size; ++i) output.put(static_cast<char>(byte_at(i)));
    expect(bool(output), "write fixture file");
}

void read_matches(lite_torrent *client, std::int64_t offset, int expected)
{
    std::array<unsigned char, 4096> buffer{};
    int count = -2;
    auto const deadline = std::chrono::steady_clock::now() + 25s;
    while (count == -2 && std::chrono::steady_clock::now() < deadline)
        count = lite_torrent_read(client, offset, buffer.data(), static_cast<int>(buffer.size()));
    expect(count == expected, "read expected byte count from the selected file");
    for (int i = 0; i < count; ++i)
        expect(buffer[i] == byte_at(offset + i), "file-relative offset must map to original verified bytes");
}

void exercise(fs::path const &root)
{
    auto const seed_path = root / "seed";
    auto const download_path = root / "download";
    fs::create_directories(seed_path / "sample");
    fs::create_directory(download_path);
    seed_file(seed_path / "sample" / "00-not-video.txt", prefix_size);
    seed_file(seed_path / "sample" / "01-selected.mp4", video_size);
    seed_file(seed_path / "sample" / "02-other.mov", piece);

    lt::create_torrent creation({{"sample/00-not-video.txt", prefix_size},
                                 {"sample/01-selected.mp4", video_size},
                                 {"sample/02-other.mov", piece}}, piece, lt::create_torrent::v1_only);
    // Network isolation is enforced by loopback binding and disabled discovery.
    // The private protocol flag is different: upstream disables ut_metadata for
    // a known private torrent, so a magnet cannot get its metainfo from this seeder.
    lt::error_code error;
    lt::set_piece_hashes(creation, seed_path.string(), error);
    expect(!error, "hash fixture data");
    auto const bytes = creation.generate_buf();
    auto params = lt::load_torrent_buffer(bytes, error, {});
    expect(!error, "read generated torrent");
    {
        Session direct(lite_torrent_metainfo(bytes.data(), bytes.size(), download_path.c_str()), lite_torrent_close);
        expect(direct && lite_torrent_file_count(direct.get()) == 3, "open the same list from a .torrent file");
    }
    auto const magnet = lt::make_magnet_uri(params);
    params.save_path = seed_path.string();
    params.flags &= ~(lt::torrent_flags::auto_managed | lt::torrent_flags::paused);
    params.flags |= lt::torrent_flags::seed_mode;
    lt::settings_pack settings;
    settings.set_bool(lt::settings_pack::enable_dht, false);
    settings.set_bool(lt::settings_pack::enable_lsd, false);
    settings.set_bool(lt::settings_pack::enable_upnp, false);
    settings.set_bool(lt::settings_pack::enable_natpmp, false);
    settings.set_str(lt::settings_pack::listen_interfaces, "127.0.0.1:0");
    settings.set_str(lt::settings_pack::outgoing_interfaces, "127.0.0.1");
    settings.set_int(lt::settings_pack::upload_rate_limit, 192 * 1024);
    lt::session seeder(std::move(settings));
    auto local = seeder.get_peer_class(lt::session::local_peer_class_id);
    local.upload_limit = 192 * 1024;
    seeder.set_peer_class(lt::session::local_peer_class_id, local);
    auto const seeded = seeder.add_torrent(std::move(params), error);
    expect(!error && seeded.is_valid(), "start isolated loopback seeder");
    auto port = seeder.listen_port();
    for (int i = 0; port == 0 && i < 60; ++i) {
        std::this_thread::sleep_for(50ms);
        port = seeder.listen_port();
    }
    expect(port != 0, "seeder loopback port");

    Session client(lite_torrent_magnet(magnet.c_str(), download_path.c_str()), lite_torrent_close);
    expect(bool(client), "open isolated fixture magnet");
    expect(lite_torrent_fixture_connect(client.get(), port) == 0, "connect to local peer");
    auto const deadline = std::chrono::steady_clock::now() + 25s;
    int files = 0;
    while (files == 0 && std::chrono::steady_clock::now() < deadline) {
        std::this_thread::sleep_for(75ms);
        files = lite_torrent_file_count(client.get());
    }
    expect(files == 3, "fetch three file entries from the peer");
    expect(lite_torrent_peer_count(client.get()) >= 0, "report native peer state");
    auto const metadata_size = lite_torrent_copy_metadata(client.get(), nullptr, 0);
    expect(metadata_size > 0, "export matched metadata without downloading the video");
    std::vector<char> metadata(static_cast<size_t>(metadata_size));
    expect(lite_torrent_copy_metadata(client.get(), metadata.data(), metadata.size()) == metadata_size,
           "export complete metainfo bytes");
    {
        auto const cache_path = root / "cached";
        fs::create_directory(cache_path);
        Session cached(lite_torrent_cached_magnet(magnet.c_str(), metadata.data(), metadata.size(), cache_path.c_str()), lite_torrent_close);
        expect(cached && lite_torrent_file_count(cached.get()) == 3, "open cached magnet metadata without a peer");
        auto const unrelated = "magnet:?xt=urn:btih:01234567890abcdef01234567890abcdef012345";
        Session wrong(lite_torrent_cached_magnet(unrelated, metadata.data(), metadata.size(), cache_path.c_str()), lite_torrent_close);
        expect(!wrong, "never use cached metadata for a different magnet");
    }
    std::array<char, 1024> name{};
    std::int64_t size = 0;
    expect(lite_torrent_file(client.get(), 0, name.data(), name.size(), &size) == 0, "skip non-video");
    expect(lite_torrent_select(client.get(), 0) < 0, "reject non-video index");
    expect(lite_torrent_file(client.get(), 1, name.data(), name.size(), &size) == 1, "list selected video");
    expect(std::string(name.data()) == "01-selected.mp4" && size == video_size, "preserve provider file index");
    expect(lite_torrent_select(client.get(), 1) == 0, "select video at its exact index");

    read_matches(client.get(), 0, 4096);
    auto const early = lite_torrent_fixture_downloaded(client.get());
    expect(early >= 0 && early < video_size, "bytes must arrive before the file finishes");
    read_matches(client.get(), piece - prefix_size - 16, 16);
    read_matches(client.get(), video_size - 200, 200);
    read_matches(client.get(), video_size, 0);
    lite_torrent_cancel(client.get());
    expect(lite_torrent_read(client.get(), 0, name.data(), 32) == -3, "cancel stops reads");
    client.reset();
    fs::remove_all(download_path);
    expect(!fs::exists(download_path), "caller removes scratch after engine closes");
    std::printf("Private peer fixture passed: magnet metadata, original file index, verified bytes before completion "
                "(%lld/%d), boundary/seek/EOF, cancel and scratch removal. Not AVPlayer evidence.\n",
                static_cast<long long>(early), video_size);
}
}

int main(int argc, char *argv[])
{
    if (argc != 2) return 2;
    try {
        exercise(fs::path(argv[1]));
        return 0;
    } catch (std::exception const &error) {
        std::fprintf(stderr, "Torrent peer fixture failed: %s\n", error.what());
        return 1;
    }
}
