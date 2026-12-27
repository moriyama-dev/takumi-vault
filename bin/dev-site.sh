#!/usr/bin/env bash
#
# Throwaway WordPress site in Docker for developing and checking this plugin.
#
#   bin/dev-site.sh up       start MySQL + WordPress, install WordPress, deploy and activate the plugin
#   bin/dev-site.sh deploy   copy the working tree into the site again (bin/deploy.sh)
#   bin/dev-site.sh test     run every suite in tests/, or only the ones named: test test-db-restore
#   bin/dev-site.sh check    run Plugin Check against the running site
#   bin/dev-site.sh wp ...   run a WP-CLI command against the site
#   bin/dev-site.sh status   show the containers, volumes and network this script created
#   bin/dev-site.sh down     remove the containers, volumes and network (images are kept)
#   bin/dev-site.sh clean    down, then also remove the local state directory
#
# The site listens on 127.0.0.1 only. Everything created is labelled so that
# "down" removes exactly what "up" made and nothing else.
#
set -euo pipefail

SLUG="takumi-vault"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# A second site can run beside the first, for example on MariaDB:
#   TKVAULT_DEV_NAME=maria TKVAULT_DEV_PORT=18091 TKVAULT_DEV_DB_IMAGE=mariadb:11.4 bin/dev-site.sh up
NAME="tkv-dev${TKVAULT_DEV_NAME:+-${TKVAULT_DEV_NAME}}"
STATE="${XDG_STATE_HOME:-${HOME}/.local/state}/${SLUG}-dev-site${TKVAULT_DEV_NAME:+-${TKVAULT_DEV_NAME}}"
PORT="${TKVAULT_DEV_PORT:-18081}"
URL="http://127.0.0.1:${PORT}"

LABEL="moriyama.test=${SLUG}${TKVAULT_DEV_NAME:+-${TKVAULT_DEV_NAME}}"
NET="${NAME}-net"
DB="${NAME}-db"
WP="${NAME}-wp"
DB_VOL="${NAME}-db-data"
WP_VOL="${NAME}-wp-html"
BACKUP_VOL="${NAME}-backups"

# Outside the web root, as on a real host, and shared with the WP-CLI container.
BACKUP_DIR="/var/www/private"

DB_IMAGE="${TKVAULT_DEV_DB_IMAGE:-mysql:8.0}"
WP_IMAGE="wordpress:php8.3-apache"
CLI_IMAGE="wordpress:cli-php8.3"

PLUGIN_SRC="${STATE}/plugins"
PLUGIN_DST="/var/www/html/wp-content/plugins/${SLUG}"

log() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

secret() {
	local file="${STATE}/$1"
	if [[ ! -s "${file}" ]]; then
		head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24 > "${file}"
		chmod 600 "${file}"
	fi
	cat "${file}"
}

db_env() {
	printf -- '-e\nWORDPRESS_DB_HOST=%s\n-e\nWORDPRESS_DB_NAME=wordpress\n-e\nWORDPRESS_DB_USER=wp\n-e\nWORDPRESS_DB_PASSWORD=%s\n' \
		"${DB}" "$(secret db-password)"
}

wp_cli() {
	local -a env
	mapfile -t env < <(db_env)
	docker run --rm -i \
		--label "${LABEL}" \
		--network "container:${WP}" \
		--volumes-from "${WP}" \
		--user 33:33 \
		--cap-drop ALL \
		--security-opt no-new-privileges \
		--pids-limit 256 \
		--memory 512m \
		-e HOME=/tmp \
		"${env[@]}" \
		"${CLI_IMAGE}" wp "$@"
}

deploy() {
	TKVAULT_WP_PLUGINS="${PLUGIN_SRC}" "${ROOT}/bin/deploy.sh"
}

wait_for_db() {
	local i
	for i in $(seq 1 60); do
		if docker exec "${DB}" sh -c '$(command -v mariadb-admin || command -v mysqladmin) "$@"' ping ping -h 127.0.0.1 -uwp -p"$(secret db-password)" --silent >/dev/null 2>&1; then
			return 0
		fi
		sleep 2
	done
	die "MySQL did not become ready; see: docker logs ${DB}"
}

cmd_up() {
	mkdir -p "${STATE}" "${PLUGIN_SRC}"
	chmod 700 "${STATE}"
	deploy

	docker network inspect "${NET}" >/dev/null 2>&1 || docker network create --label "${LABEL}" "${NET}" >/dev/null
	docker volume inspect "${DB_VOL}" >/dev/null 2>&1 || docker volume create --label "${LABEL}" "${DB_VOL}" >/dev/null
	docker volume inspect "${WP_VOL}" >/dev/null 2>&1 || docker volume create --label "${LABEL}" "${WP_VOL}" >/dev/null
	docker volume inspect "${BACKUP_VOL}" >/dev/null 2>&1 || docker volume create --label "${LABEL}" "${BACKUP_VOL}" >/dev/null

	if ! docker container inspect "${DB}" >/dev/null 2>&1; then
		log "Starting MySQL"
		docker run -d --name "${DB}" \
			--label "${LABEL}" \
			--network "${NET}" \
			-v "${DB_VOL}:/var/lib/mysql" \
			--cap-drop ALL \
			--cap-add CHOWN --cap-add SETUID --cap-add SETGID --cap-add DAC_OVERRIDE --cap-add FOWNER \
			--security-opt no-new-privileges \
			--pids-limit 512 \
			--memory 1g \
			-e MYSQL_RANDOM_ROOT_PASSWORD=yes \
			-e MYSQL_DATABASE=wordpress \
			-e MYSQL_USER=wp \
			-e MYSQL_PASSWORD="$(secret db-password)" \
			"${DB_IMAGE}" >/dev/null
	fi
	wait_for_db

	if ! docker container inspect "${WP}" >/dev/null 2>&1; then
		log "Starting WordPress on ${URL}"
		# Apache listens on the same port inside, so that the site can reach
		# itself under its own address, which background jobs depend on.
		local -a env
		mapfile -t env < <(db_env)
		docker run -d --name "${WP}" \
			--label "${LABEL}" \
			--network "${NET}" \
			-p "127.0.0.1:${PORT}:${PORT}" \
			-v "${WP_VOL}:/var/www/html" \
			-v "${BACKUP_VOL}:${BACKUP_DIR}" \
			-v "${PLUGIN_SRC}/${SLUG}:${PLUGIN_DST}:ro" \
			--cap-drop ALL \
			--cap-add CHOWN --cap-add SETUID --cap-add SETGID --cap-add DAC_OVERRIDE --cap-add FOWNER \
			--cap-add NET_BIND_SERVICE --cap-add KILL \
			--security-opt no-new-privileges \
			--pids-limit 512 \
			--memory 1g \
			"${env[@]}" \
			-e WORDPRESS_DEBUG=1 \
			-e WORDPRESS_CONFIG_EXTRA="define( 'WP_DEBUG_LOG', true ); define( 'WP_DEBUG_DISPLAY', false ); define( 'WP_ENVIRONMENT_TYPE', 'local' );" \
			"${WP_IMAGE}" \
			bash -c 'sed -i "s/^Listen 80$/Listen $0/" /etc/apache2/ports.conf && sed -i "s/<VirtualHost \*:80>/<VirtualHost *:$0>/" /etc/apache2/sites-available/000-default.conf && exec docker-entrypoint.sh apache2-foreground' "${PORT}" >/dev/null
	fi

	local i
	for i in $(seq 1 60); do
		docker exec "${WP}" test -f /var/www/html/wp-config.php 2>/dev/null && break
		sleep 1
	done

	docker exec "${WP}" chown www-data:www-data "${BACKUP_DIR}"

	if ! wp_cli core is-installed >/dev/null 2>&1; then
		log "Installing WordPress"
		wp_cli core install \
			--url="${URL}" \
			--title="Takumi Vault dev" \
			--admin_user=admin \
			--admin_password="$(secret admin-password)" \
			--admin_email=admin@example.com \
			--skip-email >/dev/null
		wp_cli rewrite structure '/%postname%/' >/dev/null
	fi

	wp_cli plugin activate "${SLUG}" >/dev/null
	# Activation picks a directory by itself, which in the short-lived WP-CLI
	# container is gone a moment later.
	wp_cli option update tkvault_backup_dir "${BACKUP_DIR}" >/dev/null
	wp_cli takumi-vault check >/dev/null 2>&1 || true # Creates what it finds missing.
	log "Ready: ${URL}/wp-admin/  (user: admin, password in ${STATE}/admin-password)"
}

# --- tests -------------------------------------------------------------------

cmd_test() {
	docker container inspect "${WP}" >/dev/null 2>&1 || die "the site is not running; run: bin/dev-site.sh up"
	deploy
	local -a suites=( "$@" )
	if [[ ${#suites[@]} == 0 ]]; then
		suites=( test-cli test-job-runner test-db-dump test-file-backup test-db-restore test-file-restore test-scheduler test-permissions test-restore-confirm )
	fi

	# The suites are not part of the plugin, so they are copied next to it.
	docker exec "${WP}" rm -rf /tmp/tkvault-tests
	docker cp -q "${ROOT}/tests" "${WP}:/tmp/tkvault-tests"
	docker exec "${WP}" sh -c 'rm -rf /var/www/html/.tkvault-tests && cp -r /tmp/tkvault-tests /var/www/html/.tkvault-tests && chmod -R o+rX /var/www/html/.tkvault-tests'

	local suite output failed=0
	for suite in "${suites[@]}"; do
		output="$(wp_cli eval-file "/var/www/html/.tkvault-tests/${suite}.php" 2>&1 </dev/null)" || true
		printf '%-24s %s\n' "${suite}" "$(grep '^====' <<<"${output}" || echo 'did not finish')"
		if ! grep -q ' 0 failed' <<<"${output}"; then
			failed=1
			grep -E '\[FAIL\]|Fatal|Error' <<<"${output}" || tail -n 5 <<<"${output}"
		fi
	done
	docker exec "${WP}" rm -rf /var/www/html/.tkvault-tests
	[[ "${failed}" == 0 ]]
}

cmd_check() {
	wp_cli plugin is-installed plugin-check || wp_cli plugin install plugin-check >/dev/null
	wp_cli plugin activate plugin-check >/dev/null
	wp_cli plugin check "${SLUG}"
	wp_cli plugin deactivate plugin-check >/dev/null
}

cmd_status() {
	docker ps -a --filter "label=${LABEL}" --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}'
	docker volume ls --filter "label=${LABEL}" --format '{{.Name}}'
	docker network ls --filter "label=${LABEL}" --format '{{.Name}}'
}

cmd_down() {
	local ids
	ids="$(docker ps -aq --filter "label=${LABEL}")"
	[[ -n "${ids}" ]] && docker rm -f ${ids} >/dev/null
	ids="$(docker volume ls -q --filter "label=${LABEL}")"
	[[ -n "${ids}" ]] && docker volume rm ${ids} >/dev/null
	ids="$(docker network ls -q --filter "label=${LABEL}")"
	[[ -n "${ids}" ]] && docker network rm ${ids} >/dev/null
	log "Removed the dev site (images are kept)"
}

case "${1:-}" in
	up) cmd_up ;;
	deploy) deploy ;;
	test) shift; cmd_test "$@" ;;
	check) cmd_check ;;
	wp) shift; wp_cli "$@" ;;
	status) cmd_status ;;
	down) cmd_down ;;
	clean) cmd_down; rm -rf "${STATE}"; log "Removed ${STATE}" ;;
	*) sed -n '3,13p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
