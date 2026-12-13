#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Copyclipzer"
BUILD_DIR=".build/release"
APP_BUNDLE="$APP_NAME.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RESOURCES_DIR="$CONTENTS/Resources"
FRAMEWORKS_DIR="$CONTENTS/Frameworks"

echo "→ Compilation en release..."
swift build -c release

echo "→ Nettoyage du bundle précédent..."
rm -rf "$APP_BUNDLE"

echo "→ Montage du bundle .app..."
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" "$FRAMEWORKS_DIR"
cp "$BUILD_DIR/$APP_NAME" "$MACOS_DIR/$APP_NAME"
cp Resources/Info.plist "$CONTENTS/Info.plist"

# Les traductions (Localizable.strings fr/en) sont compilées par SwiftPM dans un bundle
# SÉPARÉ, pas dans le binaire. L'accesseur `Bundle.module` généré par SwiftPM le cherche
# à côté de l'app et dans Contents/Resources, et fait un fatalError s'il ne le trouve
# pas : sans cette copie, l'application empaquetée plante au premier appel de
# NSLocalizedString. Le nom vient du paquet et de la cible (voir Localisation.swift).
cp -R "$BUILD_DIR/${APP_NAME}_${APP_NAME}.bundle" "$RESOURCES_DIR/"

# Sparkle, le moteur de mise a jour. Le binaire le cherche dans Contents/Frameworks (rpath
# pose par Package.swift) : sans cette copie, l'app meurt au lancement sur « Library not
# loaded ». `cp -R` garde les liens symboliques internes du framework (Versions/Current),
# que la signature exige intacts.
cp -R "$BUILD_DIR/Sparkle.framework" "$FRAMEWORKS_DIR/"

# Gitleaks, le moteur du filtre de secrets. Il est EMBARQUÉ dans le bundle : une
# machine sans Homebrew doit quand même filtrer, et la version qui juge les copies
# doit être celle qu'on a testée, pas celle qui traîne dans le PATH de l'utilisateur.
# Le binaire est cherché par GITLEAKS_BIN, puis dans le PATH ; sans lui, on refuse de
# construire un bundle qui prétendrait filtrer sans moteur.
GITLEAKS="${GITLEAKS_BIN:-$(command -v gitleaks || true)}"
if [ -z "$GITLEAKS" ] || [ ! -x "$GITLEAKS" ]; then
	echo "! gitleaks introuvable : installe-le (brew install gitleaks) ou pose GITLEAKS_BIN" >&2
	exit 1
fi
GITLEAKS_VERSION=$("$GITLEAKS" version 2>/dev/null | head -1)
if [ -z "$GITLEAKS_VERSION" ]; then
	echo "! $GITLEAKS ne répond pas à « version »" >&2
	exit 1
fi
echo "→ Gitleaks $GITLEAKS_VERSION embarqué..."
cp "$GITLEAKS" "$RESOURCES_DIR/gitleaks"
chmod +x "$RESOURCES_DIR/gitleaks"
printf '%s\n' "$GITLEAKS_VERSION" > "$RESOURCES_DIR/gitleaks-version.txt"
cp Resources/GITLEAKS-LICENSE.txt "$RESOURCES_DIR/GITLEAKS-LICENSE.txt"

echo "→ Signature..."
# Identite STABLE, et non plus ad-hoc. Une signature ad-hoc change d'empreinte a
# chaque construction, et macOS invalide alors l'autorisation Accessibilite SANS
# decocher la case : il fallait retirer puis rajouter l'app apres chaque build.
# Avec ce certificat local, l'exigence designee devient
#   identifier "io.github.copyclipzer" and certificate leaf = H"..."
# qui ne cite aucune empreinte de binaire, donc l'autorisation survit aux builds.
# Le certificat se recree avec docs/CERTIFICAT-LOCAL.md s'il disparait du trousseau.
IDENTITE="Copyclipzer Local"
if security find-identity 2>/dev/null | grep -q "$IDENTITE"; then
	codesign --force --sign "$IDENTITE" "$RESOURCES_DIR/gitleaks"
	codesign --force --deep --sign "$IDENTITE" "$APP_BUNDLE"
else
	echo "  ! certificat \"$IDENTITE\" absent du trousseau, repli en ad-hoc"
	echo "  ! l'autorisation Accessibilite devra etre refaite apres CHAQUE build"
	codesign --force --sign - "$RESOURCES_DIR/gitleaks"
	codesign --force --deep --sign - "$APP_BUNDLE"
fi
codesign --verify --strict "$RESOURCES_DIR/gitleaks"

echo
echo "✓ $APP_BUNDLE construit"
echo "  Lancer   : open $APP_BUNDLE"
echo "  Installer: ./install.sh"
echo
echo "  Après CHAQUE reconstruction, l'empreinte de la signature ad-hoc change, et"
echo "  macOS cesse d'honorer l'autorisation Accessibilité sans décocher la case."
echo "  Réglages Système > Confidentialité et sécurité > Accessibilité : retirer"
echo "  Copyclipzer avec le bouton moins, puis le rajouter."
