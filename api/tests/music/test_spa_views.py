from funkwhale_api.common import utils


def _meta_contents(response):
    metas = utils.parse_meta(response.content.decode())
    return [item.get("content") for item in metas], metas


def test_library_track(spa_html, no_api_auth, client, factories, settings):
    upload = factories["music.Upload"](
        playable=True,
        track__disc_number=1,
        track__attachment_cover=None,
        track__album__with_cover=True,
    )
    track = upload.track
    url = f"/library/tracks/{track.pk}"

    response = client.get(url)

    contents, metas = _meta_contents(response)
    assert track.title not in contents
    assert all(item.get("property") != "og:audio" for item in metas)
    assert all(item.get("property") != "twitter:player" for item in metas)


def test_library_album(spa_html, no_api_auth, client, factories, settings):
    track = factories["music.Upload"](
        playable=True, track__disc_number=1, track__album__with_cover=True
    ).track
    album = track.album
    url = f"/library/albums/{album.pk}"

    response = client.get(url)

    contents, metas = _meta_contents(response)
    assert album.title not in contents
    assert all(item.get("property") != "twitter:player" for item in metas)


def test_library_artist(spa_html, no_api_auth, client, factories, settings):
    album = factories["music.Album"](with_cover=True)
    factories["music.Upload"](playable=True, track__album=album)
    artist = album.artist
    url = f"/library/artists/{artist.pk}"

    response = client.get(url)

    contents, metas = _meta_contents(response)
    assert artist.name not in contents
    assert all(item.get("property") != "twitter:player" for item in metas)


def test_library_playlist(spa_html, no_api_auth, client, factories, settings):
    playlist = factories["playlists.Playlist"](privacy_level="everyone")
    track = factories["music.Upload"](
        playable=True, track__album__with_cover=True
    ).track
    playlist.insert_many([track])

    url = f"/library/playlists/{playlist.pk}"

    response = client.get(url)

    expected_metas = [
        {
            "tag": "meta",
            "property": "og:url",
            "content": utils.join_url(settings.FUNKWHALE_URL, url),
        },
        {"tag": "meta", "property": "og:title", "content": playlist.name},
        {"tag": "meta", "property": "og:type", "content": "music.playlist"},
    ]

    metas = utils.parse_meta(response.content.decode())

    # Public playlist name stays. Album art and the player do not: the
    # tracks live in a private library.
    assert metas[: len(expected_metas)] == expected_metas
    images = [
        item.get("content", "") for item in metas if item.get("property") == "og:image"
    ]
    assert images == [] or all("android-chrome" in image for image in images)
    assert all(item.get("property") != "twitter:player" for item in metas)
    assert track.album.title not in [item.get("content") for item in metas]


def test_library_playlist_empty(spa_html, no_api_auth, client, factories, settings):
    playlist = factories["playlists.Playlist"](privacy_level="everyone")

    url = f"/library/playlists/{playlist.pk}"

    response = client.get(url)

    expected_metas = [
        {
            "tag": "meta",
            "property": "og:url",
            "content": utils.join_url(settings.FUNKWHALE_URL, url),
        },
        {"tag": "meta", "property": "og:title", "content": playlist.name},
        {"tag": "meta", "property": "og:type", "content": "music.playlist"},
    ]

    metas = utils.parse_meta(response.content.decode())

    # we only test our custom metas, not the default ones
    assert metas[: len(expected_metas)] == expected_metas


def test_library_library(spa_html, no_api_auth, client, factories, settings):
    library = factories["music.Library"](description="hello world")
    url = f"/library/{library.uuid}"

    response = client.get(url)

    contents, _metas = _meta_contents(response)
    assert library.name not in contents
    assert library.description not in contents
