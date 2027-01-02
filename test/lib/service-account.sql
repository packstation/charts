-- For create_service_account in requests.sh, which sets token.
INSERT INTO users (id, issuer, subject, name)
VALUES ('usr_test', 'service', 'test', 'test'),
       ('usr_owner', 'local', 'owner', 'owner');

INSERT INTO service_accounts (user_id, responsible_groups, responsible_users)
VALUES ('usr_test', '{}', '{usr_owner}');

INSERT INTO grants (id, role, user_id)
VALUES ('grt_test', 'submitter', 'usr_test');

INSERT INTO service_tokens (id, user_id, name, hash, destination, networks, created_at, expires_at)
VALUES ('tok_test', 'usr_test', 'test', sha256(:'token'::bytea), 'central', '{}', now(), now() + interval '1 hour');
