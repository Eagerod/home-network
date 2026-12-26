#!/usr/bin/env sh
#
# Update secrets.
#
# Options (environment variables; unset values fall back to the default):
#   INCLUDE_EXTERNAL_CERTS  create the external wildcard tls secrets   (default: false)
#   INCLUDE_BARE_DOMAIN     create the bare-domain tls secrets         (default: false)
#   INCLUDE_INTERNAL_CERTS  create the internal wildcard tls secrets   (default: true)
#   INCLUDE_INTERNAL_TLS     create a kubernetes.io/tls secret "internal-tls" (default: false)
#   INCLUDE_EXTERNAL_TLS     create a kubernetes.io/tls secret "external-tls" (default: false)
#   INCLUDE_EXTERNAL_BARE_TLS create a kubernetes.io/tls secret "external-bare-tls" (default: false)
#
# Values are matched case-insensitively; true/yes/1/on enable, anything else disables.
set -euf

INTERNAL_WILDCARD_SECRET_NAME=internal-certificate-files
INTERNAL_WILDCARD_COMBINED_SECRET_NAME=internal-certificate-file
INTERNAL_WILDCARD_ARCHIVE=/etc/letsencrypt/archive/internal.aleemhaji.com-0001

INTERNAL_GARAGE_WILDCARD_SECRET_NAME=garage-internal-certificate-files
INTERNAL_GARAGE_WILDCARD_COMBINED_SECRET_NAME=garage-internal-certificate-file
INTERNAL_GARAGE_WILDCARD_ARCHIVE=/etc/letsencrypt/archive/garage.internal.aleemhaji.com-0001

WILDCARD_SECRET_NAME=external-certificate-files
WILDCARD_COMBINED_SECRET_NAME=external-certificate-file
WILDCARD_ARCHIVE=/etc/letsencrypt/archive/aleemhaji.com-0001

BARE_DOMAIN_SECRET_NAME=tls.aleemhaji.com
BARE_DOMAIN_COMBINED_SECRET_NAME=tls-pem.aleemhaji.com
BARE_DOMAIN_ARCHIVE=/etc/letsencrypt/archive/aleemhaji.com

INTERNAL_TLS_SECRET_NAME=internal-tls
EXTERNAL_TLS_SECRET_NAME=external-tls
EXTERNAL_BARE_TLS_SECRET_NAME=external-bare-tls

INCLUDE_EXTERNAL_CERTS="${INCLUDE_EXTERNAL_CERTS:-false}"
INCLUDE_BARE_DOMAIN="${INCLUDE_BARE_DOMAIN:-false}"
INCLUDE_INTERNAL_CERTS="${INCLUDE_INTERNAL_CERTS:-true}"
INCLUDE_INTERNAL_TLS="${INCLUDE_INTERNAL_TLS:-false}"
INCLUDE_EXTERNAL_TLS="${INCLUDE_EXTERNAL_TLS:-false}"
INCLUDE_EXTERNAL_BARE_TLS="${INCLUDE_EXTERNAL_BARE_TLS:-false}"

option_enabled() {
	case "$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')" in
		true | yes | 1 | on) return 0 ;;
		false | no | 0 | off | "") return 1 ;;
		*)
			echo >&2 "warning: unrecognized option value '${1}', treating as disabled"
			return 1
			;;
	esac
}

replace_certificates() {
	if [ -z "$1" ] || [ -z "$2" ]; then
		echo >&2 "Can't replace certs because cert name or path isn't present"
		exit 1
	fi

	cert_name="$1"
	cert_path="$2"

	echo >&2 "Starting to replace certificate named: ${KUBERNETES_NAMESPACE}/$cert_name"

	rsa_keyfile="$(mktemp).rsa.key"

	latest_crt="$(find "$cert_path" -iname "fullchain*.pem" | sort -V | tail -1)"
	latest_key="$(find "$cert_path" -iname "privkey*.pem" | sort -V | tail -1)"

	echo >&2 "  Cert file is: $latest_crt"
	echo >&2 "  Key file is:  $latest_key"

	openssl rsa -in "$latest_key" -out "$rsa_keyfile"

	echo "Updating ${KUBERNETES_NAMESPACE}/$cert_name..."
	kubectl create secret generic -n "${KUBERNETES_NAMESPACE}" "$cert_name" -o yaml \
			--dry-run=client \
			--save-config \
			--from-file="tls.key=$latest_key" \
			--from-file="tls.crt=$latest_crt" \
			--from-file="tls.rsa.key=$rsa_keyfile" |\
		kubectl apply -f -

	rm "$rsa_keyfile"
}

replace_combined_certificate() {
	if [ -z "$1" ] || [ -z "$2" ]; then
		echo >&2 "Can't replace certs because cert name or path isn't present"
		exit 1
	fi

	cert_name="$1"
	cert_path="$2"

	echo >&2 "Starting to replace combined certificate named: ${KUBERNETES_NAMESPACE}/$cert_name"

	combined_file="$(mktemp).pem"

	latest_crt="$(find "$cert_path" -iname "fullchain*.pem" | sort -V | tail -1)"
	latest_key="$(find "$cert_path" -iname "privkey*.pem" | sort -V | tail -1)"

	echo >&2 "  Cert file is: $latest_crt"
	echo >&2 "  Key file is:  $latest_key"

	cat "$latest_crt" "$latest_key" > "$combined_file"

	echo "Updating ${KUBERNETES_NAMESPACE}/$cert_name..."
	kubectl create secret generic -n "${KUBERNETES_NAMESPACE}" "$cert_name" -o yaml \
			--dry-run=client \
			--save-config \
			--from-file="keycert.pem=$combined_file" |\
		kubectl apply -f -

	rm "$combined_file"
}

create_tls_secret() {
	if [ -z "$1" ] || [ -z "$2" ]; then
		echo >&2 "Can't create tls secret because secret name or cert path isn't present"
		exit 1
	fi

	secret_name="$1"
	cert_path="$2"

	echo >&2 "Starting to create tls-typed secret named: ${KUBERNETES_NAMESPACE}/$secret_name"

	latest_crt="$(find "$cert_path" -iname "fullchain*.pem" | sort -V | tail -1)"
	latest_key="$(find "$cert_path" -iname "privkey*.pem" | sort -V | tail -1)"

	echo >&2 "  Cert file is: $latest_crt"
	echo >&2 "  Key file is:  $latest_key"

	echo "Updating ${KUBERNETES_NAMESPACE}/$secret_name..."
	kubectl create secret tls -n "${KUBERNETES_NAMESPACE}" "$secret_name" \
			--cert="$latest_crt" \
			--key="$latest_key" \
			--dry-run=client \
			-o yaml |\
		kubectl apply -f -
}

if option_enabled "$INCLUDE_INTERNAL_CERTS"; then
	replace_certificates "$INTERNAL_WILDCARD_SECRET_NAME" "$INTERNAL_WILDCARD_ARCHIVE"
	replace_combined_certificate "$INTERNAL_WILDCARD_COMBINED_SECRET_NAME" "$INTERNAL_WILDCARD_ARCHIVE"

	replace_certificates "$INTERNAL_GARAGE_WILDCARD_SECRET_NAME" "$INTERNAL_GARAGE_WILDCARD_ARCHIVE"
	replace_combined_certificate "$INTERNAL_GARAGE_WILDCARD_COMBINED_SECRET_NAME" "$INTERNAL_GARAGE_WILDCARD_ARCHIVE"
fi

if option_enabled "$INCLUDE_INTERNAL_TLS"; then
	create_tls_secret "$INTERNAL_TLS_SECRET_NAME" "$INTERNAL_WILDCARD_ARCHIVE"
fi

if option_enabled "$INCLUDE_EXTERNAL_CERTS"; then
	replace_certificates "$WILDCARD_SECRET_NAME" "$WILDCARD_ARCHIVE"
	replace_combined_certificate "$WILDCARD_COMBINED_SECRET_NAME" "$WILDCARD_ARCHIVE"
fi

if option_enabled "$INCLUDE_EXTERNAL_TLS"; then
	create_tls_secret "$EXTERNAL_TLS_SECRET_NAME" "$WILDCARD_ARCHIVE"
fi

if option_enabled "$INCLUDE_BARE_DOMAIN"; then
	replace_certificates "$BARE_DOMAIN_SECRET_NAME" "$BARE_DOMAIN_ARCHIVE"
	replace_combined_certificate "$BARE_DOMAIN_COMBINED_SECRET_NAME" "$BARE_DOMAIN_ARCHIVE"
fi

if option_enabled "$INCLUDE_EXTERNAL_BARE_TLS"; then
	create_tls_secret "$EXTERNAL_BARE_TLS_SECRET_NAME" "$BARE_DOMAIN_ARCHIVE"
fi
