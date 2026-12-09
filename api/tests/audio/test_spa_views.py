import pytest
from django.urls import reverse

from funkwhale_api.common import utils


@pytest.mark.parametrize("attribute", ["uuid", "preferred_username"])
def test_channel_detail(attribute, spa_html, no_api_auth, client, factories, settings):
    channel = factories["audio.Channel"](
        library__privacy_level="everyone", artist__with_cover=True
    )
    factories["music.Upload"](playable=True, library=channel.library)
    url = f"/channels/{utils.recursive_getattr(channel, attribute)}"

    response = client.get(url)

    assert response.status_code == 200
    metas = utils.parse_meta(response.content.decode())
    contents = [item.get("content") for item in metas]
    assert channel.artist.name not in contents
    assert all(item.get("property") != "twitter:player" for item in metas)


def test_oembed_channel(factories, no_api_auth, api_client, settings):
    channel = factories["audio.Channel"](artist__with_cover=True)
    url = reverse("api:v1:oembed")
    obj_url = f"https://test.com/channels/{channel.uuid}"

    response = api_client.get(url, {"url": obj_url, "format": "json"})

    assert response.status_code == 400
