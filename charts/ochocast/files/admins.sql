-- Gives the application's administrator role (user_entity.role = 'admin') to the e-mail addresses
-- listed in :emails (comma-separated, compared without case), once each has signed in: the backend
-- creates a user's row at the first sign-in. Run again and again: it only promotes, never demotes,
-- and touches no other row. The chart runs it every 5 minutes (admins), Compose too (ADMIN_EMAILS).
-- usage: psql -X -v ON_ERROR_STOP=1 -v emails="a@example.org,b@example.org" -f admins.sql
SELECT to_regclass('user_entity') IS NOT NULL AS ready \gset
\if :ready
UPDATE user_entity SET role = 'admin'
 WHERE lower(email) = ANY (string_to_array(lower(regexp_replace(:'emails', '\s', '', 'g')), ','))
   AND role IS DISTINCT FROM 'admin'
RETURNING 'admins: ' || email || ' is now an administrator' AS promoted;
\else
\echo 'admins: no user table yet (first start), nothing to do'
\endif
