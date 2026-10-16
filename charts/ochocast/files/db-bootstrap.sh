#!/bin/sh
# First start on an EMPTY database: create the schema from the entities, then mark every
# migration as applied. The migration history cannot be replayed from zero (some migrations
# alter tables that later ones create), so a fresh install must start from this baseline.
# Once a migration is recorded, this script does nothing and the backend's own
# "migration:run" applies new migrations as usual.
set -eu
cd /usr/src/app
cfg=dist/config/typeorm.config.js
typeorm=node_modules/.bin/typeorm

if "$typeorm" migration:show -d "$cfg" | grep -q '\[X\]'; then
  echo "db-bootstrap: database already initialised, nothing to do"
  exit 0
fi

echo "db-bootstrap: empty database, creating the schema from the entities"
"$typeorm" schema:sync -d "$cfg"
"$typeorm" migration:run --fake -d "$cfg"
echo "db-bootstrap: done"
