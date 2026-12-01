"""Carga el .env de la raíz para scripts auxiliares del proyecto Omegas."""

from pathlib import Path

try:
    from dotenv import load_dotenv
except ImportError:  # Permite importar scripts aunque falte la dependencia opcional.
    load_dotenv = None


PROJECT_ROOT = Path(__file__).resolve().parent


def load_project_environment():
    """Carga variables locales sin sobrescribir las configuradas en el proceso."""
    if load_dotenv is None:
        return False
    return load_dotenv(PROJECT_ROOT / '.env', override=False)
