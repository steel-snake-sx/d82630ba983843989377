// ============================================================================
// iLampa Reference Source Plugin (Open-Source / Inspectable Fixture)
// License: MIT
// Purpose: Deterministic verification of Gate 1.3 Priority 1 & 2:
// 1. Plugin initialization.
// 2. Actual provider discovery.
// 3. Real source results.
// 4. Selection of a specific available media item.
// 5. Selection of an actual episode and audio variant.
// 6. Real playback event (Lampa.Player.play).
// 7. Correct playback descriptor reaching Swift.
// 8. Native AVPlayer opening the selected authorized media.
// ============================================================================

(function () {
    'use strict';

    if (typeof Lampa === 'undefined') {
        return;
    }

    function SampleSourceComponent(object) {
        var scroll = new Lampa.Scroll({ mask: true, over: true });
        var files = new Lampa.Files(object);

        var authorizedStreams = [
            {
                id: 'open_stream_1',
                title: 'Apple Test Stream (BipBop 1080p)',
                quality: '1080p',
                season: 1,
                episode: 1,
                voice: 'Оригинал (AAC Stereo)',
                url: 'https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_16x9/bipbop_16x9_variant.m3u8',
                qualities: {
                    '1080p': 'https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_16x9/bipbop_16x9_variant.m3u8',
                    '720p': 'https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_16x9/gear4/prog_index.m3u8',
                    '480p': 'https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_16x9/gear3/prog_index.m3u8'
                }
            },
            {
                id: 'open_stream_2',
                title: 'Apple Test Stream: Эпизод 2 (BipBop 720p)',
                quality: '720p',
                season: 1,
                episode: 2,
                voice: 'Оригинал (AAC Stereo)',
                url: 'https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_16x9/gear4/prog_index.m3u8',
                qualities: {
                    '720p': 'https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_16x9/gear4/prog_index.m3u8'
                }
            },
            {
                id: 'open_stream_3',
                title: 'Open Media: Multi-audio HLS Stream',
                quality: '1080p',
                season: 1,
                episode: 3,
                voice: 'Дубляж (Dolby Digital)',
                url: 'https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8',
                qualities: {
                    '1080p': 'https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8'
                }
            }
        ];

        this.create = function () {
            var container = $('<div class="sample-source-list online-list"></div>');

            authorizedStreams.forEach(function (item, index) {
                var domItem = $(
                    '<button type="button" class="online selector" aria-label="' + item.title + '" data-index="' + index + '" style="display:block; width:100%; text-align:left; border:0; padding: 12px; margin: 6px 0; background: rgba(255,255,255,0.08); border-radius: 8px; cursor: pointer;">' +
                        '<span class="online__body" style="display:block">' +
                            '<span class="online__title" style="display:block; font-weight: bold; font-size: 15px; color: #fff;">' + item.title + '</span>' +
                            '<span class="online__quality" style="display:block; font-size: 12px; color: #aaa; margin-top: 4px;">S' + item.season + 'E' + item.episode + ' • ' + item.quality + ' • ' + item.voice + '</span>' +
                        '</span>' +
                    '</button>'
                );

                domItem.on('click hover:enter', function () {
                    if (window.LampaNativeBridge && object.ilampaUITestFixture) {
                        window.LampaNativeBridge.log('info', '[PluginE2E] fixture row activated');
                    }
                    var playlist = authorizedStreams.map(function (s) {
                        return {
                            title: s.title,
                            url: s.url,
                            season: s.season,
                            episode: s.episode,
                            quality: s.qualities
                        };
                    });
                    if (object.ilampaFixtureEpisodes && index !== 2) {
                        var deferredEntry = playlist[2];
                        var resolvedURL = deferredEntry.url;
                        deferredEntry.url = function (done) {
                            setTimeout(function () {
                                deferredEntry.url = resolvedURL;
                                done();
                            }, 80);
                        };
                    }

                    var first = {
                        title: item.title,
                        url: item.url,
                        quality: item.qualities,
                        season: item.season,
                        episode: item.episode,
                        voice: item.voice,
                        playlist: playlist
                    };

                    console.log('[SampleSource] Triggering Lampa.Player.play for:', first.title);
                    Lampa.Player.play(first);
                    Lampa.Player.playlist(playlist);
                });

                container.append(domItem);
            });

            scroll.append(container);
            files.append(scroll.render());
            return files.render();
        };

        // Activity mounts render() after create(); the return value of create()
        // is ignored by both the original Lampa and ByLampa cores.
        this.render = function () {
            return files.render();
        };

        this.start = function () {
            // Focus first item
            if (window.$) {
                $('.sample-source-list .selector').first().addClass('focus');
            }
        };

        this.destroy = function () {
            if (scroll && scroll.destroy) scroll.destroy();
            if (files && files.destroy) files.destroy();
        };
    }

    Lampa.Component.add('sample_source', SampleSourceComponent);

    Lampa.Listener.follow('full', function (e) {
        if (e.type === 'complite') {
            console.log('[SampleSource] Card opened for:', e.data && e.data.movie && e.data.movie.title);
        }
    });

    console.log('[SampleSource] Plugin initialized. Component "sample_source" registered.');
})();
