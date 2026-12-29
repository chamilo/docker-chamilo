# Chamilo LMS — single-container runtime (PHP FPM + nginx).
#
# Slim / docker-only image: the LMS source is NOT vendored into this repo.
# It is fetched at build time from a pinned ref of chamilo/chamilo-lms, so
# the image is fully reproducible and this repo stays small.
#
# Stages (php and dev have one version per system):
#   assets : Node — fetch the source at the pinned ref and build the front-end
#            (webpack Encore -> public/build/). Without it every page of an
#            installed LMS fails ("entrypoints.json does not exist").
#   php    : the official PHP image + extensions + nginx, compilers removed.
#            It is php-debian or php-alpine, chosen with PHP_OS.
#   base   : a copy of the php stage's files + Composer: everything the two
#            images below share, except the settings.
#   settings : base + the vhost, the PHP settings and the scripts.
#   dev    : settings + git and pcov, WITHOUT the LMS: dev/chamilo-dev mounts a
#            working tree there. Built only with `--target dev`. It is dev-debian
#            or dev-alpine, chosen with PHP_OS too.
#   final  : base + the built source + Composer dependencies + the settings.
#            The default target: it must stay the last stage.
ARG PHP_VER=8.3
# System the final image is based on: `debian` (default) or `alpine` (smaller,
# experimental: see README.md).
ARG PHP_OS=debian
# PHP extensions the LMS needs, for both systems. opcache and mbstring are added
# below, for the PHP versions that don't have them built in.
ARG PHP_EXTENSIONS="bcmath exif gd intl ldap pdo pdo_mysql pdo_pgsql soap xsl zip"
# Node major for the asset build. Must ship corepack (Node <= 24), which runs
# the yarn version the LMS pins (packageManager in its package.json).
ARG NODE_VER=24

# GitHub repository the LMS is fetched from (owner/name). Override it to build a
# fix pushed to a fork before it is merged:
#   --build-arg CHAMILO_LMS_REPO=<you>/chamilo-lms --build-arg CHAMILO_LMS_REF=<sha>
ARG CHAMILO_LMS_REPO=chamilo/chamilo-lms

# Pinned ref of that repository. Bump to release a new LMS version.
# Accepts a git tag (e.g. v3.0.0-beta.2) or a full commit SHA; for ad-hoc builds
# also a branch name or a short SHA (GitHub's archive URL resolves them). Pin a
# tag or full SHA for anything reproducible: Docker caches this step by its
# text, so a branch that moved is NOT fetched again unless you build with
# --no-cache.
ARG CHAMILO_LMS_REF=v3.0.2

# --- assets -------------------------------------------------------------------
# The full node image (not -slim): it has curl for the fetch and git, which
# yarn needs for the git dependencies the LMS's yarn.lock may contain. Only
# the built tree leaves this stage, so its size doesn't matter.
FROM docker.io/library/node:${NODE_VER} AS assets
ARG CHAMILO_LMS_REPO
ARG CHAMILO_LMS_REF
WORKDIR /src
# The tarball has one top-level dir (chamilo-lms-<ref>); strip it so the path
# is the same for a tag or a full SHA. Same steps as the LMS's own CI:
# corepack + `yarn install` + `encore production`. node_modules and the yarn
# cache are build-only: dropped before the tree is handed to the final stage.
# So are the sources in assets/, except en_US.json: the LMS reads its keys at
# runtime, to serve the terms of the sublanguages to the Vue pages.
RUN curl -fsSL "https://github.com/${CHAMILO_LMS_REPO}/archive/${CHAMILO_LMS_REF}.tar.gz" \
      | tar -xz --strip-components=1 \
    && corepack enable \
    && yarn install --immutable \
    && NODE_OPTIONS=--max-old-space-size=4096 yarn run encore production \
    && test -f public/build/entrypoints.json \
    && test -f assets/locales/en_US.json \
    && find assets -type f ! -path assets/locales/en_US.json -delete \
    && find assets -type d -empty -delete \
    && rm -rf node_modules .yarn/cache /root/.cache /root/.yarn

# --- php on Debian --------------------------------------------------------------
FROM php:${PHP_VER}-fpm AS php-debian
ARG PHP_EXTENSIONS

# System packages + PHP extensions the LMS needs.
#   curl/ca-certificates : Composer zip dists (TLS); the healthcheck
#   nginx               : serves the LMS over HTTP (front controller -> FPM)
#   locales             : the base image has only C/POSIX. The LMS's utf8_sort()
#                         sorts with the first of <lang>.utf8, en.utf8,
#                         en_US.utf8, en_GB.utf8 that exists, and leaves the
#                         list unsorted if none does. en_US.UTF-8 is generated
#                         below and is the default (LANG, in the final stage).
#   poppler-utils       : pdftotext, which the LMS runs to extract PDF text
#                         (indexing, the admin's "external converters" check).
# git is intentionally omitted — every Composer dependency in composer.lock
# ships a zip dist (no VCS-only packages), so Composer downloads archives via
# the PHP zip extension instead of cloning.
# The -dev packages are only needed to compile the extensions: the end of this
# RUN keeps the libraries the extensions link to and removes the rest, with the
# compilers of the official image ($PHPIZE_DEPS). Those are in a layer of that
# image, so removing them only saves space because the final stage copies the
# resulting files into an empty image.
RUN apt-get update && apt-get install -y --no-install-recommends \
      curl \
      ca-certificates \
      nginx \
      locales \
      # libgpgme (a dependency of poppler) accepts gnupg or gpg: naming gpg avoids
      # the whole GnuPG suite (dirmngr, gpg-agent, gpgsm, pinentry).
      gpg \
      poppler-utils \
    && sed -i 's/^# *\(en_US.UTF-8 UTF-8\)/\1/' /etc/locale.gen \
    && locale-gen \
    && keep="$(apt-mark showmanual)" \
    && apt-get install -y --no-install-recommends \
      libicu-dev \
      libfreetype-dev \
      libjpeg62-turbo-dev \
      libwebp-dev \
      libldap-dev \
      libpng-dev \
      libonig-dev \
      libpq-dev \
      libxml2-dev \
      libxslt1-dev \
      libzip-dev \
    # opcache is built into PHP core from 8.5; before that it is an extension.
    && if php -r 'exit(PHP_VERSION_ID >= 80500 ? 0 : 1);'; then OPCACHE=; else OPCACHE=opcache; fi \
    # mbstring: compiled into the base image up to 8.5, but not in 8.6's.
    && if php -m | grep -qx mbstring; then MBSTRING=; else MBSTRING=mbstring; fi \
    # Unless told otherwise, gd has no JPEG, WebP or FreeType. The LMS sends every
    # uploaded image through gd, and draws the contact form's captcha with it.
    && docker-php-ext-configure gd --with-freetype --with-jpeg --with-webp \
    && docker-php-ext-install -j$(nproc) \
      $PHP_EXTENSIONS \
      $MBSTRING \
      $OPCACHE \
    # Mark the packages that own the linked libraries as wanted, purge the rest.
    && extdir="$(php -r 'echo ini_get("extension_dir");')" \
    && apt-mark auto '.*' > /dev/null \
    && apt-mark manual $keep > /dev/null \
    && ldd "$extdir"/*.so \
      | awk '/=> \// { sub("^/(usr/)?", "", $3); print "*" $3 }' | sort -u \
      | xargs -r dpkg-query --search | cut -d: -f1 | sort -u \
      | xargs -r apt-mark manual \
    # libc6-dev by name: PHPIZE_DEPS has libc-dev, a virtual package apt skips here.
    && apt-get purge -y --auto-remove $PHPIZE_DEPS libc6-dev \
    # A missing library would only show up as a PHP startup warning.
    && ! ldd "$extdir"/*.so /usr/local/bin/php /usr/local/sbin/php-fpm | grep 'not found' \
    && rm -rf /var/lib/apt/lists/*

# --- php on Alpine --------------------------------------------------------------
# The same as above with Alpine's packages. The official Alpine image has no
# compilers, so here they are installed and removed too.
FROM php:${PHP_VER}-fpm-alpine AS php-alpine
ARG PHP_EXTENSIONS
#   coreutils       : entrypoint.sh needs its `cp -n`; Alpine's own silently skips
#                     folders that exist
#   icu-data-full   : all languages for the intl extension (Alpine's default is English only)
#   poppler-utils   : pdftotext, as on Debian
#   setpriv, shadow : entrypoint.sh's development mode (Alpine's own setpriv
#                     can't change the user, and it has no usermod)
# The virtual package must be called .phpize-deps: docker-php-ext-install looks
# for that name and would otherwise install and remove the compilers itself.
RUN apk add --no-cache ca-certificates coreutils curl icu-data-full nginx poppler-utils setpriv shadow \
    && apk add --no-cache --virtual .phpize-deps \
      $PHPIZE_DEPS \
      freetype-dev \
      icu-dev \
      libjpeg-turbo-dev \
      libpng-dev \
      libpq-dev \
      libwebp-dev \
      libxml2-dev \
      libxslt-dev \
      libzip-dev \
      oniguruma-dev \
      openldap-dev \
    && if php -r 'exit(PHP_VERSION_ID >= 80500 ? 0 : 1);'; then OPCACHE=; else OPCACHE=opcache; fi \
    && if php -m | grep -qx mbstring; then MBSTRING=; else MBSTRING=mbstring; fi \
    && docker-php-ext-configure gd --with-freetype --with-jpeg --with-webp \
    && docker-php-ext-install -j$(nproc) $PHP_EXTENSIONS $MBSTRING $OPCACHE \
    # Keep the libraries the extensions link to.
    && apk add --no-cache $(scanelf --needed --nobanner --format '%n#p' --recursive "$(php -r 'echo ini_get("extension_dir");')" \
      | tr ',' '\n' | sort -u | sed 's/^/so:/') \
    && apk del --no-network .phpize-deps \
    # nginx: read the vhost from conf.d inside http{}, and run as www-data, as on Debian.
    && sed -i -e '/^include .*conf\.d/d' -e 's/http\.d/conf.d/' -e 's/^user .*/user www-data;/' /etc/nginx/nginx.conf \
    && rm -rf /etc/nginx/http.d /etc/nginx/conf.d && mkdir /etc/nginx/conf.d \
    # Same user number as on Debian, so that a volume works with both images.
    && sed -i 's/^www-data:x:82:82:/www-data:x:33:33:/' /etc/passwd \
    && sed -i 's/^www-data:x:82:/www-data:x:33:/' /etc/group \
    && chown -R www-data:www-data /var/lib/nginx /var/log/nginx

# --- php ----------------------------------------------------------------------
# The one PHP_OS picks (COPY --from doesn't expand variables).
FROM php-${PHP_OS} AS php

# --- base ---------------------------------------------------------------------
# An empty image, so that the layers of the official PHP image (353 MB of
# compilers) are not part of this one. FROM scratch inherits no settings: these
# are the official image's, less the ones only used to compile PHP itself.
# PHPIZE_DEPS lists the packages to install before adding a PHP extension. Alpine
# also needs dpkg, left out because on Debian these packages get purged afterwards.
FROM scratch AS base
COPY --from=php / /
ENV PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    PHP_INI_DIR=/usr/local/etc/php \
    PHPIZE_DEPS="autoconf dpkg-dev file g++ gcc libc-dev make pkgconf re2c" \
    LANG=en_US.UTF-8
STOPSIGNAL SIGQUIT

# Layer order matters for build caching: everything above the big source +
# Composer RUN of the final stage must change only when the LMS ref, the PHP
# version or the extension list changes. Files edited often (nginx.conf, PHP
# runtime settings, entrypoint, healthcheck) are in the `settings` stage, and the
# final stage copies them AFTER that RUN, so editing them rebuilds a few small
# layers instead of re-running Composer (and, with no cache hit on the assets
# stage, the whole front-end build). Don't move them to `base`.

# Web tier: drop the stock default vhost (ours is added further down).
RUN rm -f /etc/nginx/sites-enabled/default \
    && rm -rf /var/www/html

# PHP memory limit for the command line: the build and `bin/console`. PHP's
# default of 128M is too little: `assets:install` (run by Composer in the build)
# peaks at about 180 MB and `cache:clear` at about 600 MB. 4G is what the LMS's
# own updater sets for the database migrations. The limit for web requests is
# set on the FPM pool further down.
RUN echo "memory_limit=4G" > /usr/local/etc/php/conf.d/zz-memory.ini

# Composer, from the official image (no installer piped into php).
COPY --from=docker.io/library/composer:2 /usr/bin/composer /usr/local/bin/composer

# How a container starts, in both images. The scripts come from the `settings` stage.
#
# The entrypoint links the persistent state (/var/lib/chamilo — mount a
# volume there) into the app tree, then runs the command. The default command,
# `web`, runs PHP-FPM + nginx and stops the container if either one dies; any
# other command runs as-is (e.g. `php bin/console ...`).
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["web"]

EXPOSE 80

# Healthy = nginx answers and reaches PHP-FPM (see healthcheck.sh). Note:
# podman ignores HEALTHCHECK when building in its default OCI format (use
# `--format docker`); docker-compose.yml repeats the check, which works on
# both.
HEALTHCHECK --start-period=30s --interval=30s --timeout=10s --retries=3 \
  CMD ["/usr/local/bin/healthcheck.sh"]

# --- settings -----------------------------------------------------------------
# The runtime configuration, shared by the two images.
FROM base AS settings

# The vhost: listens on :80, proxies .php to PHP-FPM at 127.0.0.1:9000,
# docroot /app/chamilo-lms/public.
COPY nginx.conf /etc/nginx/conf.d/default.conf

# Production PHP settings. The base image ships no php.ini at all, so PHP
# falls back to its built-in defaults (display_errors=1, 2M uploads). Start
# from the upstream production ini, then apply the LMS's needs on top:
#   * uploads: match nginx's client_max_body_size (64m), or large uploads
#     fail in PHP even though nginx accepted them;
#   * expose_php off: no X-Powered-By version banner;
#   * opcache sized for a Symfony app (~20k files). Timestamps stay validated
#     (every 2s): the installer and admin actions rewrite PHP files under
#     var/cache, and a stale opcache would serve the old ones.
# Runtime memory limit: the FPM `www` pool defaults to 256M (php_value, which
# outranks the ini's 4G), so an ordinary web request can't
# allocate unboundedly. It is php_value, not php_admin_value, on purpose: the
# LMS raises the limit itself where it needs more (the installer sets -1, the
# updater 4G), and php_admin_value would block that — a fresh install then
# dies at 256M.
RUN cp /usr/local/etc/php/php.ini-production /usr/local/etc/php/php.ini \
    && { \
         echo "upload_max_filesize = 64M"; \
         echo "post_max_size = 64M"; \
         echo "max_execution_time = 300"; \
         echo "expose_php = Off"; \
         echo "date.timezone = UTC"; \
         echo "opcache.memory_consumption = 256"; \
         echo "opcache.interned_strings_buffer = 32"; \
         echo "opcache.max_accelerated_files = 20000"; \
         echo "opcache.revalidate_freq = 2"; \
       } > /usr/local/etc/php/conf.d/zz-chamilo.ini \
    && echo "php_value[memory_limit] = 256M" >> /usr/local/etc/php-fpm.d/www.conf

COPY --chmod=0755 entrypoint.sh healthcheck.sh chamilo-env chamilo-exec /usr/local/bin/

# --- dev ----------------------------------------------------------------------
# For dev/chamilo-dev, which mounts a Chamilo working tree over /app/chamilo-lms:
# the LMS of the final image would be hidden by it, so it is not here. This image
# is smaller, and is built without Node or the front-end.
#   git  : some of the LMS's tests list the tracked files (git ls-files), and are
#          skipped without it.
#   pcov : code coverage for PHPUnit. Off by default, as it slows PHP down: use
#          `php -d pcov.enabled=1 bin/phpunit --coverage-...`. Not in 8.6, whose
#          official image has no pecl.
FROM settings AS dev-debian
RUN apt-get update && apt-get install -y --no-install-recommends git \
    && if command -v pecl > /dev/null; then \
         keep="$(apt-mark showmanual)" \
         && apt-get install -y --no-install-recommends $PHPIZE_DEPS \
         && pecl install pcov \
         && docker-php-ext-enable pcov \
         && echo "pcov.enabled=0" >> /usr/local/etc/php/conf.d/docker-php-ext-pcov.ini \
         && apt-mark auto '.*' > /dev/null \
         && apt-mark manual $keep > /dev/null \
         && apt-get purge -y --auto-remove; \
       fi \
    && rm -rf /var/lib/apt/lists/* /tmp/pear \
    # The mounted tree belongs to the host user, and git refuses the tree of
    # somebody else.
    && git config --system --add safe.directory '*' \
    && install -d -o www-data -g www-data /var/lib/chamilo

# The same with Alpine's packages.
FROM settings AS dev-alpine
RUN apk add --no-cache git \
    && if command -v pecl > /dev/null; then \
         apk add --no-cache --virtual .phpize-deps $PHPIZE_DEPS dpkg \
         && pecl install pcov \
         && docker-php-ext-enable pcov \
         && echo "pcov.enabled=0" >> /usr/local/etc/php/conf.d/docker-php-ext-pcov.ini \
         && apk del --no-network .phpize-deps; \
       fi \
    && rm -rf /tmp/pear \
    && git config --system --add safe.directory '*' \
    && install -d -o www-data -g www-data /var/lib/chamilo

FROM dev-${PHP_OS} AS dev
WORKDIR /app/chamilo-lms

# --- final --------------------------------------------------------------------
FROM base

# Copy in the source (with its built assets) from the assets stage, install
# Composer deps, and chown — ONE layer.
#
# Copy: through a read-only bind mount of the assets stage, rather than a
# COPY, so the files are written in this same layer (see "DO NOT split" below).
#
# Composer: production packages only. APP_ENV=prod, for this command only: its
# `assets:install` script boots the Symfony kernel, which in the default dev
# environment needs bundles that --no-dev leaves out. No database is needed.
#
# Chown: the FPM `www` pool already runs as `www-data` (www.conf), but the app
# tree is root-owned, so the pool workers couldn't write to the runtime dirs
# Symfony writes constantly (var/cache, var/log, var/upload) — proven
# Permission-denied. Hand the tree to the runtime user.
#
# DO NOT split this back into separate RUNs: the `chown -R` on files that
# were written in *earlier* layers triggers an overlayfs copy-up — every file
# is duplicated into the upper layer before its metadata changes — which adds
# a ~600 MB phantom layer (image went 1.2 GB -> 1.83 GB when this was split).
# In ONE layer the chown acts on in-layer files: no copy-up.
# (No real caching is lost: a ref change rebuilds all of these steps anyway,
# so the work is identical — only the layer count differs.)
# These ARGs look unused but must stay: podman does not notice that the mounted
# stage changed and would reuse this layer, i.e. ship the previous LMS version
# (or, for CHAMILO_LMS_REPO, the code of another repository with the same ref).
ARG CHAMILO_LMS_REPO
ARG CHAMILO_LMS_REF
ARG NODE_VER
RUN --mount=type=bind,from=assets,source=/src,target=/mnt/lms \
    mkdir -p /app \
    && cp -a /mnt/lms /app/chamilo-lms \
    && cd /app/chamilo-lms \
    && APP_ENV=prod APP_DEBUG=0 composer install --no-interaction --no-dev --optimize-autoloader \
    && rm -rf /root/.composer /root/.cache/composer \
    && chown -R www-data:www-data /app/chamilo-lms \
    && install -d -o www-data -g www-data /var/lib/chamilo

WORKDIR /app/chamilo-lms

# The settings, after the big layer (see the note on layer order in `base`).
COPY --from=settings /etc/nginx/conf.d/default.conf /etc/nginx/conf.d/default.conf
COPY --from=settings /usr/local/etc/ /usr/local/etc/
COPY --from=settings /usr/local/bin/entrypoint.sh /usr/local/bin/healthcheck.sh \
     /usr/local/bin/chamilo-env /usr/local/bin/chamilo-exec /usr/local/bin/
