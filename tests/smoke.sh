#!/usr/bin/env bash
set -Eeuo pipefail

image="${1:?usage: smoke.sh IMAGE EXPECTED_PHP_PREFIX}"
expected_php="${2:?usage: smoke.sh IMAGE EXPECTED_PHP_PREFIX}"
name="wordpress-smoke-${RANDOM}-${RANDOM}"

cleanup() {
    docker rm -f "$name" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker run -d \
    --name "$name" \
    --network none \
    --memory 768m \
    --memory-swap 768m \
    --pids-limit 128 \
    -e WORDPRESS_DB_HOST=database:3306 \
    -e WORDPRESS_DB_NAME=wordpress \
    -e WORDPRESS_DB_USER=wordpress \
    -e WORDPRESS_DB_PASSWORD=smoke-test-only \
    "$image" >/dev/null

for _ in $(seq 1 60); do
    if [[ "$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$name")" == healthy ]]; then
        break
    fi
    if [[ "$(docker inspect --format '{{.State.Status}}' "$name")" != running ]]; then
        docker logs "$name"
        exit 1
    fi
    sleep 2
done

[[ "$(docker inspect --format '{{.State.Health.Status}}' "$name")" == healthy ]]
[[ "$(docker exec "$name" curl -fsS http://127.0.0.1:8080/.byway-health)" == pong ]]
[[ "$(docker exec "$name" curl -sS -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/wp-config-docker.php)" == 403 ]]

for query in '' '?redirect_probe=1'; do
    redirect="$(docker exec "$name" curl -sS --max-time 5 \
        -H 'Host: wordpress.example.test' \
        -H 'X-Forwarded-Proto: https' \
        -H 'X-Forwarded-Port: 443' \
        -o /dev/null -w '%{http_code} %header{location}' \
        "http://127.0.0.1:8080/wp-admin$query")"
    if [[ "$redirect" != "301 /wp-admin/$query" ]]; then
        printf 'Unexpected /wp-admin%s redirect: %s\n' "$query" "$redirect" >&2
        exit 1
    fi
done

docker exec -i "$name" sh -c \
    'cat > /var/www/html/byway-real-ip-test.php' <<'PHP'
<?php echo $_SERVER["REMOTE_ADDR"];
PHP
[[ "$(docker exec "$name" curl -fsS \
    -H 'X-Forwarded-For: 203.0.113.42' \
    http://127.0.0.1:8080/byway-real-ip-test.php)" == 203.0.113.42 ]]
docker exec "$name" rm /var/www/html/byway-real-ip-test.php

docker exec "$name" php -r \
    'exit(strpos(PHP_VERSION, $argv[1]) === 0 ? 0 : 1);' -- "$expected_php"
case "$expected_php" in
    7.4)
        docker exec "$name" sh -c \
            'gzip -dc /usr/share/doc/php7.4-common/changelog.Debian.gz | grep -Fq "CVE-2026-109618, CVE-2026-109619"'
        ;;
    8.4|8.5)
        if [[ "$expected_php" == 8.4 ]]; then minimum_php=8.4.27; else minimum_php=8.5.12; fi
        docker exec "$name" php -r \
            'exit(version_compare(PHP_VERSION, $argv[1], ">=") ? 0 : 1);' -- "$minimum_php"
        ;;
esac
docker exec "$name" php --ri redis >/dev/null
docker exec "$name" php --ri imagick >/dev/null
docker exec "$name" php -l /var/www/html/wp-config.php >/dev/null
docker exec "$name" sh -eu -c '! grep -q "put your unique phrase here" /var/www/html/wp-config.php'
docker exec --user www-data "$name" wp core version --skip-plugins --skip-themes >/dev/null
docker exec "$name" byway-check-nginx-version
docker exec "$name" grep -Fq 'signed-by=/usr/share/keyrings/byway-nginx.asc' /etc/apt/sources.list.d/byway-nginx.list
docker exec "$name" test -s /usr/share/keyrings/byway-nginx.asc
docker exec "$name" nginx -t
docker exec "$name" php-fpm --test
if docker exec "$name" curl --max-time 2 -sS http://127.0.0.1:80/ >/dev/null 2>&1; then
    echo 'Unexpected NGINX default listener on port 80' >&2
    exit 1
fi

docker stop --time 30 "$name" >/dev/null
[[ "$(docker inspect --format '{{.State.ExitCode}}' "$name")" == 0 ]]
