-- For scanner.sh: the newest policy with the scanner acme instead of ClamAV, whose signatures have no age.
INSERT INTO policy_versions (version, document)
SELECT version + 1,
       regexp_replace(replace(document, 'clamav', 'acme'), 'maxSignatureAge: [0-9]+d', 'maxSignatureAge: any')
FROM policy_versions
ORDER BY version DESC
LIMIT 1;
