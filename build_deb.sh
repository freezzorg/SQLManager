#!/bin/bash
#
# Сборка deb-пакета SQLManager.
#
#   ./build_deb.sh           # версия вычисляется автоматически (см. ниже)
#   ./build_deb.sh 1.6.0     # явная версия
#
# Сборка не меняет файлы, хранящиеся в git: пакет собирается во временном каталоге
# build/pkgroot (build/ в .gitignore), версия и размер подставляются в копию control.
#
# Автоматическая версия: берётся большая из версии в debian/DEBIAN/control и версий
# уже собранных пакетов build/sqlmanager-X.Y.Z-amd64.deb; если пакет с такой версией
# уже есть, увеличивается patch. Чтобы перейти на новую minor/major версию,
# поменяйте Version в debian/DEBIAN/control (например, на 1.6.0) и закоммитьте.
#
# Источники пакета:
#   debian/DEBIAN/control, conffiles, postinst, prerm, postrm  - метаданные и сценарии установки
#   sources/                                                   - systemd, logrotate
#   config.example.yaml                                        - config.yaml пакета (без паролей)
#   static/, исходники Go                                      - приложение

set -euo pipefail
cd "$(dirname "$0")"

BUILD_DIR="build"
PKG_ROOT="$BUILD_DIR/pkgroot"
APP_DIR="$PKG_ROOT/opt/SQLManager"

echo "Начинаем сборку deb-пакета для SQLManager..."

# --- Проверки ---------------------------------------------------------------
if ! command -v go &>/dev/null; then
    echo "Go не установлен. Установите Go перед продолжением."
    exit 1
fi
if ! command -v dpkg-deb &>/dev/null; then
    echo "dpkg-deb не установлен. Установите dpkg-dev: sudo apt-get install -y dpkg-dev"
    exit 1
fi
for f in debian/DEBIAN/control debian/DEBIAN/conffiles debian/DEBIAN/postinst debian/DEBIAN/prerm \
         debian/DEBIAN/postrm config.example.yaml sources/sqlmanager sources/sqlmanager.service \
         sources/mnt-sql_backups.mount; do
    if [ ! -f "$f" ]; then
        echo "Не найден файл $f"
        exit 1
    fi
done

# --- Версия -----------------------------------------------------------------
# Сравнение версий X.Y.Z: выводит большую из двух
max_version() {
    printf '%s\n%s\n' "$1" "$2" | sort -t. -k1,1n -k2,2n -k3,3n | tail -1
}

if [ $# -ge 1 ]; then
    VERSION="$1"
    if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        echo "Версия должна быть в формате X.Y.Z: $VERSION"
        exit 1
    fi
else
    VERSION=$(grep '^Version:' debian/DEBIAN/control | awk '{print $2}')
    for deb in "$BUILD_DIR"/sqlmanager-*-amd64.deb; do
        [ -e "$deb" ] || continue
        v=$(basename "$deb" | sed -E 's/^sqlmanager-([0-9]+\.[0-9]+\.[0-9]+)-amd64\.deb$/\1/')
        [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && VERSION=$(max_version "$VERSION" "$v")
    done
    if [ -e "$BUILD_DIR/sqlmanager-$VERSION-amd64.deb" ]; then
        IFS='.' read -r major minor patch <<<"$VERSION"
        VERSION="$major.$minor.$((patch + 1))"
    fi
fi
PACKAGE="$BUILD_DIR/sqlmanager-$VERSION-amd64.deb"
if [ -e "$PACKAGE" ]; then
    echo "Пакет $PACKAGE уже существует. Укажите другую версию."
    exit 1
fi
echo "Версия пакета: $VERSION"

# --- Каталог сборки ---------------------------------------------------------
rm -rf "$PKG_ROOT"
mkdir -p "$PKG_ROOT/DEBIAN" "$APP_DIR" "$PKG_ROOT/usr/bin" "$PKG_ROOT/etc/systemd/system" \
         "$PKG_ROOT/etc/logrotate.d" "$PKG_ROOT/etc/smbcredentials" "$PKG_ROOT/var/log/sqlmanager"

# Метаданные и сценарии установки (копии, оригиналы не меняются)
cp debian/DEBIAN/control debian/DEBIAN/conffiles debian/DEBIAN/postinst debian/DEBIAN/prerm \
   debian/DEBIAN/postrm "$PKG_ROOT/DEBIAN/"
chmod 755 "$PKG_ROOT/DEBIAN/postinst" "$PKG_ROOT/DEBIAN/prerm" "$PKG_ROOT/DEBIAN/postrm"
chmod 644 "$PKG_ROOT/DEBIAN/control" "$PKG_ROOT/DEBIAN/conffiles"

# Файлы приложения
cp -r static "$APP_DIR/"
# Пример конфигурации (без паролей) становится config.yaml пакета.
# Это conffile: при обновлении пакета dpkg не перезапишет config.yaml, настроенный на сервере.
cp config.example.yaml "$APP_DIR/config.yaml"
sed -i "s/^version:.*/version: $VERSION/" "$APP_DIR/config.yaml"

# systemd и logrotate
cp sources/sqlmanager "$PKG_ROOT/etc/logrotate.d/"
cp sources/mnt-sql_backups.mount sources/sqlmanager.service "$PKG_ROOT/etc/systemd/system/"

# Сборка приложения (статическая, для совместимости)
echo "Собираем приложение..."
CGO_ENABLED=0 go build -ldflags="-s -w -extldflags=-static" -a -tags netgo -o "$APP_DIR/sqlmanager" .

# Скрипты запуска
cat >"$APP_DIR/start.sh" <<'EOF'
#!/bin/bash
cd /opt/SQLManager
exec ./sqlmanager
EOF
cat >"$PKG_ROOT/usr/bin/sqlmanager" <<'EOF'
#!/bin/bash
# Скрипт для запуска SQLManager
cd /opt/SQLManager
exec /opt/SQLManager/sqlmanager "$@"
EOF
chmod 755 "$APP_DIR/sqlmanager" "$APP_DIR/start.sh" "$PKG_ROOT/usr/bin/sqlmanager"

# Версия и размер - только в копии control
SIZE_KB=$(du -sk --exclude=DEBIAN "$PKG_ROOT" | cut -f1)
sed -i "s/^Version:.*/Version: $VERSION/" "$PKG_ROOT/DEBIAN/control"
if grep -q '^Installed-Size:' "$PKG_ROOT/DEBIAN/control"; then
    sed -i "s/^Installed-Size:.*/Installed-Size: $SIZE_KB/" "$PKG_ROOT/DEBIAN/control"
else
    sed -i "/^Description:/i Installed-Size: $SIZE_KB" "$PKG_ROOT/DEBIAN/control"
fi

# --- Пакет ------------------------------------------------------------------
echo "Создаем deb-пакет..."
dpkg-deb --root-owner-group --build "$PKG_ROOT" "$PACKAGE"
rm -rf "$PKG_ROOT"

echo "Сборка завершена. Пакет: $PACKAGE"
