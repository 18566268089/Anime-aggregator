from __future__ import annotations

import hashlib
import hmac
from typing import Optional

from fastapi import Depends, Header, HTTPException, Query, status

from app.core.config import Settings, get_settings


def verify_api_token(
    x_api_token: Optional[str] = Header(default=None, alias="X-API-Token"),
    token_query: Optional[str] = Query(default=None, alias="token"),
    settings: Settings = Depends(get_settings),
) -> str:
    provided = x_api_token or token_query
    if not provided or not hmac.compare_digest(provided, settings.api_token):
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid or missing X-API-Token",
        )
    return provided


def sign_proxy_params(url: str, source: str, kind: str, secret: str) -> str:
    payload = f"{kind}|{source}|{url}".encode("utf-8")
    return hmac.new(secret.encode("utf-8"), payload, hashlib.sha256).hexdigest()[:32]


def verify_proxy_access(
    url: str,
    source: str,
    kind: str,
    sig: Optional[str],
    x_api_token: Optional[str],
    token_query: Optional[str],
    settings: Settings,
) -> None:
    if x_api_token and hmac.compare_digest(x_api_token, settings.api_token):
        return
    if token_query and hmac.compare_digest(token_query, settings.api_token):
        return
    if sig:
        expected = sign_proxy_params(url=url, source=source, kind=kind, secret=settings.api_token)
        if hmac.compare_digest(sig, expected):
            return
    raise HTTPException(
        status_code=status.HTTP_401_UNAUTHORIZED,
        detail="Unauthorized proxy request",
    )
