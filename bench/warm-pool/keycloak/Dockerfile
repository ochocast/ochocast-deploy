# The chart's Keycloak with its build-time options baked in (the ones charts/ochocast/templates/keycloak.yaml
# sets), so that its "start" finds nothing to rebuild. Same pinned image as the chart.
FROM quay.io/keycloak/keycloak:26.3.5@sha256:357829ec7c4693397533035092ad13b0644bcc95ded311f33a3738c4d9e9bdba
ENV KC_DB=postgres KC_CACHE=ispn KC_METRICS_ENABLED=true KC_HEALTH_ENABLED=true KC_HTTP_RELATIVE_PATH=/auth
RUN /opt/keycloak/bin/kc.sh build
