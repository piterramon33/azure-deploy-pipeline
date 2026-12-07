import pytest

WIDGET = {"name": "Widget", "description": "A sample widget", "price": 9.99}


def _create(client, **overrides):
    response = client.post("/items", json={**WIDGET, **overrides})
    assert response.status_code == 201
    return response.json()


def test_create_item_returns_created_resource(client):
    body = _create(client)

    assert body["id"] > 0
    assert body["name"] == "Widget"
    assert body["price"] == 9.99
    assert "created_at" in body


def test_list_is_empty_initially(client):
    response = client.get("/items")

    assert response.status_code == 200
    assert response.json() == []


def test_list_supports_pagination(client):
    for index in range(3):
        _create(client, name=f"Item {index}")

    response = client.get("/items", params={"limit": 2, "offset": 1})

    assert [item["name"] for item in response.json()] == ["Item 1", "Item 2"]


def test_get_item_by_id(client):
    created = _create(client)

    response = client.get(f"/items/{created['id']}")

    assert response.status_code == 200
    # created_at is left out: SQLite (tests) drops the UTC offset that
    # PostgreSQL keeps, so its serialized form differs after a round trip.
    fetched = response.json()
    assert {k: v for k, v in fetched.items() if k != "created_at"} == {
        k: v for k, v in created.items() if k != "created_at"
    }


def test_patch_updates_only_sent_fields(client):
    created = _create(client)

    response = client.patch(f"/items/{created['id']}", json={"price": 19.5})

    assert response.status_code == 200
    body = response.json()
    assert body["price"] == 19.5
    assert body["name"] == "Widget"
    assert body["description"] == "A sample widget"


def test_delete_removes_item(client):
    created = _create(client)

    assert client.delete(f"/items/{created['id']}").status_code == 204
    assert client.get(f"/items/{created['id']}").status_code == 404


@pytest.mark.parametrize("method", ["get", "patch", "delete"])
def test_missing_item_returns_404(client, method):
    kwargs = {"json": {"price": 1}} if method == "patch" else {}

    response = getattr(client, method)("/items/999", **kwargs)

    assert response.status_code == 404
    assert response.json() == {"detail": "item not found"}


@pytest.mark.parametrize(
    "payload",
    [
        {"name": "", "price": 1},
        {"name": "Widget", "price": -1},
        {"name": "Widget"},
        {"name": "x" * 101, "price": 1},
    ],
)
def test_invalid_payload_is_rejected(client, payload):
    response = client.post("/items", json=payload)

    assert response.status_code == 422


def test_invalid_pagination_is_rejected(client):
    assert client.get("/items", params={"limit": 0}).status_code == 422
    assert client.get("/items", params={"limit": 101}).status_code == 422
