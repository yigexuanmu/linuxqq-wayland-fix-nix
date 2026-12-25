# 独立打包的 Linux QQ：官方最新版 deb + LiteLoaderQQNT + 琉璃主题。
#
# 直接替代 nixpkgs 的 qq（同名 `qq`，本仓库的 overlay 与模块默认都指向它）。
# 不复用、不 override nixpkgs 的 qq 实现，所以也不受 nixpkgs 里 qq 打包方式
# 变化的影响（新旧 nixpkgs 的 qq 结构差别很大），只需要 nixpkgs 提供常规依赖。
#
# 在官方 deb 的基础上做了这些：
#   1. 用仓库钉住的官方最新版 Linux QQ（见 qqDebBySystem）。
#   2. 放入 LiteLoaderQQNT（默认 Release 1.4.1）；把 1.4.1 的
#      src/main/store.js 里 Electron 40 已删除的 fs.Dirent.path 换成
#      LiteLoader.path.plugins（同琉璃主题 README 的手动修法）。
#   3. resources/app/package.json 的 main 指向 app_launcher/liteloader.js，
#      先 require LiteLoaderQQNT，由它接管并加载 QQ 原入口。
#   4. 启动包装里设置 LITELOADERQQNT_PROFILE，并把琉璃主题（以及 plugins
#      参数里的额外插件）同步到 profile/plugins/<name>；Nix store 只读，
#      插件数据目录必须落在用户目录。用 profile 里的 .nix-store-path
#      记下来源，没变就跳过复制。
#   5. nixpkgs 原有的 NixOS 适配全部保留：autoPatchelf、libssh2 预加载、
#      gsettings/GIO、NIXOS_OZONE_WL 参数、禁自动更新（version-config）。
#
# 更新 QQ：改 qqVersion 与 qqDebBySystem 里的 url/hash。
#   url 来自 https://cdn-go.cn/qq-web/im.qq.com_new/latest/rainbow/linuxConfig.js
#   （直链要腾讯签名才能下，这里和 nixpkgs 一样在 netrcPhase 里调签名接口）；
#   hash 用 `nix hash file --type sha256 --sri QQ_xxx.deb`。
{
  lib,
  stdenv,
  fetchurl,
  fetchFromGitHub,
  jq,
  autoPatchelfHook,
  makeShellWrapper,
  wrapGAppsHook3,
  dpkg,
  writeShellApplication,

  alsa-lib,
  at-spi2-core,
  coreutils,
  cups,
  glib,
  gnused,
  gtk3,
  libdrm,
  libpulseaudio,
  libgcrypt,
  libkrb5,
  libgbm,
  nss,
  libxdamage,
  libssh2,
  libGL,
  libuuid,
  libayatana-appindicator,
  libnotify,
  systemdLibs,
  # 当前 nixpkgs 的 nettle 已到 4.0（libnettle.so.9 / libhogweed.so.7），
  # QQ 自带的 avsdk/librtmp.so 仍链接 libnettle.so.8 / libhogweed.so.6，
  # autoPatchelfHook 会报依赖找不到；补回 nettle_3（soname 不冲突）。
  # 旧 nixpkgs 没有 nettle_3 时 callPackage 传 null，不影响。
  nettle_3 ? null,
}:
{
  # LiteLoaderQQNT 源码，默认 Release 1.4.1。
  liteloaderSrc ? fetchFromGitHub {
    owner = "LiteLoaderQQNT";
    repo = "LiteLoaderQQNT";
    rev = "1.4.1";
    hash = "sha256-eIaQhRsXVoomi46VcwVxCqgpdc4gjIEgvFdiSWAYPjs=";
  },

  # 琉璃主题（qqnt-liuli-theme 的 liteloader 分支头；main 分支是 Windows 的 SnowLora 版）。
  liuliThemeSrc ? fetchFromGitHub {
    owner = "LilycleHeart";
    repo = "qqnt-liuli-theme";
    rev = "114fe3897c67c029fe7d9b60905c6d0813b49a15";
    hash = "sha256-LorDg0hsX6NtBCE7v7iQ21bxSRnSbf0mnVqKgQ6X0s4=";
  },

  # 是否附带琉璃主题。
  liuliTheme ? true,

  # 额外插件：[{ name = "..."; src = <目录>; }]
  # name 通常等于插件 manifest 里的 slug（琉璃主题是 liuli-dsh-theme）。
  plugins ? [ ],

  commandLineArgs ? "",
  disableAutoUpdate ? true,
}:
let
  qqVersion = "3.2.36-2026-12-16";

  # Linux 官方最新版 deb（按 x86_64 / aarch64 分别钉住）。
  qqDebBySystem = {
    x86_64-linux = {
      url = "https://qqdl.gtimg.cn/qqfile/QQNTV2/9.9.38/release/1f13231a/QQ_3.2.36_261216_amd64_01.deb";
      hash = "sha256-aNp9YaB5j3nmV4j7jAdJfhgAlUw7cRDlEKV20hMS9Iw=";
    };
    aarch64-linux = {
      url = "https://qqdl.gtimg.cn/qqfile/QQNTV2/9.9.38/release/1f13231a/QQ_3.2.36_261216_arm64_01.deb";
      hash = "sha256-1SOwClL7jMgc9AcAlD+lHdV7klwiEP2oDeXr36Nk0Wc=";
    };
  };

  qqDeb =
    qqDebBySystem.${stdenv.hostPlatform.system}
      or (throw "linuxqq-wayland-fix: 还没钉住 ${stdenv.hostPlatform.system} 的 QQ deb");

  # 腾讯直链需要先调 UrlSign 接口拿签名 URL（与 nixpkgs 的 qq fetchqq 相同）。
  src = fetchurl {
    inherit (qqDeb) url hash;
    nativeBuildInputs = [ jq ];
    netrcPhase = ''
      touch netrc
      signedUrl=$(
        curl -fsS --retry 3 --connect-timeout 15 --max-time 60 -X POST "https://im.qq.com/http2rpc/gotrpc/noauth/trpc.qqntv2.urlsign.UrlSign/GetSign" \
          -H "Content-Type: application/json" \
          -H 'x-oidb: {"uint32_command":"0x9b8e","uint32_service_type":1}' \
          --data ${lib.escapeShellArg (lib.toJSON { url = qqDeb.url; })} \
          | jq -er '.data.url'
      )
      urls=("$signedUrl")
    '';
  };

  # 禁自动更新：让 ~/.config/QQ/versions/config.json 的 baseVersion/curVersion
  # 与包内 package.json 的版本一致，QQ 就不会把自己热更到 ~/.config/QQ/versions。
  versionConfigScript = writeShellApplication {
    name = "qq-version-config.sh";
    runtimeInputs = [
      coreutils
      gnused
    ];
    text = ''
      if [[ -z "''${INTERNAL_VERSION:-}" ]]; then
        echo "INTERNAL_VERSION is not set, skipping version config management"
        exit 0
      fi

      CONFIG_PATH="$HOME/.config/QQ/versions/config.json"
      CONFIG_DIR="$(dirname "$CONFIG_PATH")"

      if [[ ! -f "$CONFIG_PATH" ]]; then
        if [[ ! -d "$CONFIG_DIR" ]]; then
          echo "Creating QQ version config directory at $CONFIG_DIR"
          mkdir -p "$CONFIG_DIR"
        fi
      else
        baseVersion=$(sed -n 's/.*"baseVersion"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$CONFIG_PATH")
        currentVersion=$(sed -n 's/.*"curVersion"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$CONFIG_PATH")

        if [[ "$baseVersion" == "$INTERNAL_VERSION" && "$currentVersion" == "$INTERNAL_VERSION" ]]; then
          echo "Version config file already up to date"
          if [[ -w "$CONFIG_PATH" ]]; then
            echo "Making existing version config file read-only"
            chmod u-w "$CONFIG_PATH"
          fi
          exit 0
        fi

        if [[ ! -w "$CONFIG_PATH" ]]; then
          echo "Making existing version config file writable temporarily"
          chmod u+w "$CONFIG_PATH"
        fi
      fi

      cat > "$CONFIG_PATH" << EOF
      {
        "_comment": "This file is managed by the qq-version-config.sh to disable auto updates, do not edit it manually. Set the \`disableAutoUpdate\` option to false to disable this behavior.",
        "baseVersion": "$INTERNAL_VERSION",
        "curVersion": "$INTERNAL_VERSION",
        "buildId": "''${INTERNAL_VERSION##*-}"
      }
      EOF

      chmod u-w "$CONFIG_PATH"
    '';
  };

  allPlugins =
    lib.optional liuliTheme {
      name = "liuli-dsh-theme";
      src = liuliThemeSrc;
    }
    ++ plugins;

  # shell 片段：把插件同步进 LiteLoader 的 profile。
  # 这里不能出现单引号（外层 --run 用单引号包住整段脚本）。
  syncPlugin = plugin: ''
    plugin_dir="$LITELOADERQQNT_PROFILE/plugins/${plugin.name}"
    if [ "$(cat "$plugin_dir/.nix-store-path" 2>/dev/null)" != "${plugin.src}" ]; then
      rm -rf "$plugin_dir.tmp"
      cp -r ${plugin.src} "$plugin_dir.tmp"
      chmod -R u+w "$plugin_dir.tmp"
      printf '%s' "${plugin.src}" > "$plugin_dir.tmp/.nix-store-path"
      rm -rf "$plugin_dir"
      mv "$plugin_dir.tmp" "$plugin_dir"
    fi
  '';

  liteLoaderRun = ''
    export LITELOADERQQNT_PROFILE="''${LITELOADERQQNT_PROFILE:-''${XDG_DATA_HOME:-$HOME/.local/share}/LiteLoaderQQNT}"
    mkdir -p "$LITELOADERQQNT_PROFILE/plugins" "$LITELOADERQQNT_PROFILE/data"
    ${lib.concatMapStringsSep "\n" syncPlugin allPlugins}
  '';

  # makeShellWrapper 的参数拼成一行：可选块夹在中间时，换行续行容易断，
  # 统一交给 concatStringsSep 用空格分开，脚本内的换行只在单引号 --run 里面。
  wrapperExtra = lib.concatStringsSep " " (
    [ ''"''${gappsWrapperArgs[@]}"'' ]
    ++ lib.optionals disableAutoUpdate [
      ''--set INTERNAL_VERSION "$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' $out/opt/QQ/resources/app/package.json)"''
      "--run '${lib.getExe versionConfigScript} || true'"
    ]
    ++ [ "--run '${liteLoaderRun}'" ]
  );
in
stdenv.mkDerivation (finalAttrs: {
  pname = "qq";
  version = qqVersion;
  inherit src;

  nativeBuildInputs = [
    autoPatchelfHook
    makeShellWrapper
    wrapGAppsHook3
    dpkg
    jq
  ];

  buildInputs = [
    alsa-lib
    at-spi2-core
    cups
    glib
    gtk3
    libdrm
    libpulseaudio
    libgcrypt
    libkrb5
    libgbm
    nss
    libxdamage
  ]
  ++ lib.optional (nettle_3 != null) nettle_3;

  dontWrapGApps = true;

  runtimeDependencies =
    map lib.getLib (
      [
        systemdLibs
        libkrb5
      ]
      ++ lib.optional (nettle_3 != null) nettle_3
    );

  installPhase = ''
    runHook preInstall

    mkdir -p $out/bin
    cp -r opt $out/opt
    cp -r usr/share $out/share
    substituteInPlace $out/share/applications/qq.desktop \
      --replace-fail "Exec=/opt/QQ/qq" "Exec=qq" \
      --replace-fail "Icon=/usr/share/icons/hicolor/512x512/apps/qq.png" "Icon=qq"

    # ── LiteLoaderQQNT 本体 ──────────────────────────────
    qq_app="$out/opt/QQ/resources/app"
    cp -r ${liteloaderSrc} "$qq_app/LiteLoader"
    chmod -R u+w "$qq_app/LiteLoader"

    # LiteLoaderQQNT 1.4.1 的 store.js 用了 Electron 40 已移除的 fs.Dirent.path，
    # 按琉璃主题 README 的修法改成 LiteLoader.path.plugins。
    substituteInPlace "$qq_app/LiteLoader/src/main/store.js" \
      --replace-fail 'path.join(dirent.path, dirent.name, "manifest.json")' \
                     'path.join(LiteLoader.path.plugins, dirent.name, "manifest.json")'

    # ── 入口注入：package.json 的 main 指向 app_launcher/liteloader.js ──
    mkdir -p "$qq_app/app_launcher"
    printf 'require(String.raw`%s`);\n' "$qq_app/LiteLoader" \
      > "$qq_app/app_launcher/liteloader.js"
    ${lib.getExe jq} --indent 2 \
      --arg main "./app_launcher/liteloader.js" '.main = $main' \
      "$qq_app/package.json" > "$qq_app/package.json.tmp"
    mv "$qq_app/package.json.tmp" "$qq_app/package.json"

    makeShellWrapper $out/opt/QQ/qq $out/bin/qq \
      --prefix XDG_DATA_DIRS : "$GSETTINGS_SCHEMAS_PATH" \
      --prefix LD_PRELOAD : "${lib.makeLibraryPath [ libssh2 ]}/libssh2.so.1" \
      --prefix LD_LIBRARY_PATH : "${
        lib.makeLibraryPath [
          libGL
          libuuid
        ]
      }" \
      --add-flags "\''${NIXOS_OZONE_WL:+\''${WAYLAND_DISPLAY:+--ozone-platform=wayland --enable-features=WaylandWindowDecorations --enable-wayland-ime=true --wayland-text-input-version=3}}" \
      --add-flags ${lib.escapeShellArg commandLineArgs} \
      ${wrapperExtra}

    # 官方包自带的 libssh2 与 NixOS 的 glibc 不兼容，改用 nixpkgs 的（上面 LD_PRELOAD）
    rm -r $out/opt/QQ/resources/app/libssh2.so.1

    # 托盘与通知：QQ 按裸文件名加载这两个库，补上 store 里的符号链接
    ln -s ${libayatana-appindicator}/lib/libayatana-appindicator3.so \
      $out/opt/QQ/libappindicator3.so

    ln -s ${libnotify}/lib/libnotify.so \
      $out/opt/QQ/libnotify.so

    runHook postInstall
  '';

  meta = {
    description = "腾讯 QQ（Linux 官方最新版 + LiteLoaderQQNT + 琉璃主题）";
    homepage = "https://im.qq.com/";
    license = lib.licenses.unfree;
    sourceProvenance = with lib.sourceTypes; [ binaryNativeCode ];
    platforms = [ "x86_64-linux" "aarch64-linux" ];
    mainProgram = "qq";
  };
})
