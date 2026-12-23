from __future__ import annotations

import os
from pathlib import Path

BASE_DIR = Path(__file__).resolve().parent.parent

# Load user config from ~/.radioserver.conf
import configparser as _configparser

_config = _configparser.ConfigParser()
_config.read(Path.home() / ".radioserver.conf")

# Public mode: this instance is the anonymous public server for the
# "Music of the 20's" app. Listeners register for their own token (no API key),
# each gets a private queue, only public-domain years are served, and every
# endpoint not needed by the app is turned off. See library/public.py.
PUBLIC_MODE = _config.getboolean("server", "public", fallback=False)
SERVER_NAME = _config.get("server", "name", fallback="Music of the 20's" if PUBLIC_MODE else "radioserver")
# e.g. https://musicofthe20s.com — needed for the admin's CSRF checks behind HTTPS.
PUBLIC_URL = _config.get("server", "public_url", fallback="").rstrip("/")

SECRET_KEY = _config.get("server", "secret_key", fallback="django-insecure-change-me-before-production")
if PUBLIC_MODE and SECRET_KEY.startswith("django-insecure"):
    raise RuntimeError("Public mode needs a real [server] secret_key in ~/.radioserver.conf")

DEBUG = _config.getboolean("server", "debug", fallback=not PUBLIC_MODE)
if PUBLIC_URL:
    CSRF_TRUSTED_ORIGINS = [PUBLIC_URL]
    SECURE_PROXY_SSL_HEADER = ("HTTP_X_FORWARDED_PROTO", "https")

ALLOWED_HOSTS = ["*"]

INSTALLED_APPS = [
    "django.contrib.admin",
    "django.contrib.auth",
    "django.contrib.contenttypes",
    "django.contrib.sessions",
    "django.contrib.messages",
    "django.contrib.staticfiles",
    "library",
]

MIDDLEWARE = [
    "django.middleware.security.SecurityMiddleware",
    "whitenoise.middleware.WhiteNoiseMiddleware",
    "django.contrib.sessions.middleware.SessionMiddleware",
    "django.middleware.common.CommonMiddleware",
    "django.middleware.csrf.CsrfViewMiddleware",
    "django.contrib.auth.middleware.AuthenticationMiddleware",
    "django.contrib.messages.middleware.MessageMiddleware",
    "django.middleware.clickjacking.XFrameOptionsMiddleware",
    "library.public.PublicModeMiddleware",
]

ROOT_URLCONF = "radioserver.urls"

TEMPLATES = [
    {
        "BACKEND": "django.template.backends.django.DjangoTemplates",
        "DIRS": [],
        "APP_DIRS": True,
        "OPTIONS": {
            "context_processors": [
                "django.template.context_processors.debug",
                "django.template.context_processors.request",
                "django.contrib.auth.context_processors.auth",
                "django.contrib.messages.context_processors.messages",
            ],
        },
    },
]

WSGI_APPLICATION = "radioserver.wsgi.application"

DATABASES = {
    "default": {
        "ENGINE": "django.db.backends.sqlite3",
        "NAME": BASE_DIR / "db.sqlite3",
    }
}

DEFAULT_AUTO_FIELD = "django.db.models.BigAutoField"

LANGUAGE_CODE = "en-us"
TIME_ZONE = "America/Denver"
USE_I18N = True
USE_TZ = True

STATIC_URL = "static/"
STATIC_ROOT = BASE_DIR / "staticfiles"

# ---------------------------------------------------------------------------
# Music library settings
# ---------------------------------------------------------------------------

MUSIC_EXTENSIONS = {"mp3", "flac", "m4a", "aac", "ogg", "opus", "wav", "wma"}

MUSIC_LIBRARY_PATH = _config.get("library", "path", fallback="/path/to/your/music")

OPENAI_API_KEY = _config.get("api", "openai_key", fallback="")
ANTHROPIC_API_KEY = _config.get("api", "anthropic_key", fallback="")
GOOGLE_AI_API_KEY = _config.get("api", "google_ai_key", fallback="")
DEEPSEEK_API_KEY = _config.get("api", "deepseek_key", fallback="")
GROQ_API_KEY = _config.get("api", "groq_key", fallback="")
OPENROUTER_API_KEY = _config.get("api", "openrouter_key", fallback="")
# AI prompts and MusicBrainz/Discogs requests go through the service delegator
# (github.com/priestc/service-delegator), which logs how each service performs
SERVICE_DELEGATOR_URL = _config.get("api", "service_delegator_url", fallback="http://127.0.0.1:5055")
DISCOGS_TOKEN = _config.get("api", "discogs_token", fallback="")
DISCOGS_KEY = _config.get("api", "discogs_key", fallback="")
DISCOGS_SECRET = _config.get("api", "discogs_secret", fallback="")
