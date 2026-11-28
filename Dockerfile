# The Alpine release determines the Postfix version (3.24 ships Postfix 3.11).
# Dependabot opens a PR when a new Alpine release is available.
FROM alpine:3.24

RUN apk add --no-cache \
	bash \
	ca-certificates \
	libsasl \
	mailx \
	sed \
	postfix \
	postfix-pgsql \
	rsyslog \
	rsyslog-pgsql \
	runit

COPY service /etc/service
COPY runit_bootstrap /usr/sbin/runit_bootstrap
COPY rsyslog.conf /etc/rsyslog.conf

STOPSIGNAL SIGKILL

ENTRYPOINT ["/usr/sbin/runit_bootstrap"]
