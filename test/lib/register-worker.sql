-- For register_worker in worker.sh, which sets name, scanner and token.
INSERT INTO components (id, kind, name, scanners, created_at)
VALUES ('cmp_' || :'name', 'worker', :'name', ARRAY[:'scanner'], now());

INSERT INTO join_tokens (hash, component_id, created_at, expires_at)
VALUES (sha256(:'token'::bytea), 'cmp_' || :'name', now(), now() + interval '1 hour');
