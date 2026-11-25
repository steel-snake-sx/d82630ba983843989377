#include "LocalTorrent.h"

#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/session.hpp>
#include <libtorrent/settings_pack.hpp>
#include <utility>

// A real link against the device slice. Not run by the build probe.
int main()
{
    if (lite_torrent_magnet("not-a-magnet", "/unused")) return 3;
    libtorrent::error_code error;
    auto const params = libtorrent::parse_magnet_uri(
        "magnet:?xt=urn:btih:00112233445566778899aabbccddeeff00112233", error);
    if (error || !params.info_hashes.has_v1()) return 1;

    libtorrent::settings_pack settings;
    settings.set_bool(libtorrent::settings_pack::enable_dht, false);
    settings.set_bool(libtorrent::settings_pack::enable_lsd, false);
    settings.set_bool(libtorrent::settings_pack::enable_upnp, false);
    settings.set_bool(libtorrent::settings_pack::enable_natpmp, false);
    settings.set_str(libtorrent::settings_pack::listen_interfaces, "");
    libtorrent::session session(std::move(settings));
    return session.is_valid() ? 0 : 2;
}
