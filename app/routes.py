from typing import Annotated

from fastapi import APIRouter, Depends, HTTPException, Query, Response, status
from sqlalchemy import select, text
from sqlalchemy.exc import SQLAlchemyError
from sqlalchemy.orm import Session

from app import __version__
from app.config import get_settings
from app.database import get_session
from app.models import Item
from app.schemas import ItemCreate, ItemRead, ItemUpdate

SessionDep = Annotated[Session, Depends(get_session)]

health_router = APIRouter(tags=["health"])
items_router = APIRouter(prefix="/items", tags=["items"])


@health_router.get("/health")
def liveness() -> dict[str, str]:
    """Liveness probe: answers without touching the database."""
    settings = get_settings()
    return {
        "status": "ok",
        "version": __version__,
        "revision": settings.app_revision,
        "environment": settings.environment,
    }


@health_router.get("/health/ready")
def readiness(session: SessionDep) -> dict[str, str]:
    """Readiness probe: verifies the database is reachable."""
    try:
        session.execute(text("SELECT 1"))
    except SQLAlchemyError as exc:
        raise HTTPException(status.HTTP_503_SERVICE_UNAVAILABLE, "database unavailable") from exc
    return {"status": "ready"}


def _get_or_404(session: Session, item_id: int) -> Item:
    item = session.get(Item, item_id)
    if item is None:
        raise HTTPException(status.HTTP_404_NOT_FOUND, "item not found")
    return item


@items_router.post("", response_model=ItemRead, status_code=status.HTTP_201_CREATED)
def create_item(payload: ItemCreate, session: SessionDep) -> Item:
    item = Item(**payload.model_dump())
    session.add(item)
    session.commit()
    return item


@items_router.get("", response_model=list[ItemRead])
def list_items(
    session: SessionDep,
    limit: Annotated[int, Query(ge=1, le=100)] = 50,
    offset: Annotated[int, Query(ge=0)] = 0,
) -> list[Item]:
    query = select(Item).order_by(Item.id).limit(limit).offset(offset)
    return list(session.scalars(query))


@items_router.get("/{item_id}", response_model=ItemRead)
def get_item(item_id: int, session: SessionDep) -> Item:
    return _get_or_404(session, item_id)


@items_router.patch("/{item_id}", response_model=ItemRead)
def update_item(item_id: int, payload: ItemUpdate, session: SessionDep) -> Item:
    item = _get_or_404(session, item_id)
    for field, value in payload.model_dump(exclude_unset=True).items():
        setattr(item, field, value)
    session.commit()
    return item


@items_router.delete("/{item_id}", status_code=status.HTTP_204_NO_CONTENT)
def delete_item(item_id: int, session: SessionDep) -> Response:
    session.delete(_get_or_404(session, item_id))
    session.commit()
    return Response(status_code=status.HTTP_204_NO_CONTENT)
