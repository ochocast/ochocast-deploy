# Keycloak with its build-time options baked in. "kc.sh start" without --optimized re-runs this build
# (Quarkus augmentation) on every start, about 5 s; doing it once here takes it off each start.
# Keep the image line in step with the chart's keycloak.image (values.yaml) and Renovate's pin.
FROM quay.io/keycloak/keycloak:26.3.5@sha256:357829ec7c4693397533035092ad13b0644bcc95ded311f33a3738c4d9e9bdba
# Build-time options only; runtime ones (database URL, hostnames, admin) stay in docker-compose.yml.
ENV KC_DB=postgres KC_HEALTH_ENABLED=true KC_HTTP_RELATIVE_PATH=/auth
RUN /opt/keycloak/bin/kc.sh build
