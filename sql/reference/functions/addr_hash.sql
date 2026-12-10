-- FUNCTION: analytics.addr_hash(text)

-- DROP FUNCTION IF EXISTS analytics.addr_hash(text);

CREATE OR REPLACE FUNCTION analytics.addr_hash(
	addr text)
    RETURNS bytea
    LANGUAGE 'sql'
    COST 100
    IMMUTABLE PARALLEL SAFE 
AS $BODY$
    SELECT sha256(convert_to(addr, 'UTF8'));
$BODY$;
