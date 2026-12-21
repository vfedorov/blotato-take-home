-- Run from psql against an empty disposable database.
\set ON_ERROR_STOP on
BEGIN;
\ir schema.sql
\set account '00000000-0000-0000-0000-000000000001'
INSERT INTO automations(account_id) VALUES (:'account');
INSERT INTO automation_versions VALUES
    (1, 1, '{"trigger":{"type":"comment","equals":"pricing","platform":"instagram","posts":"all"},
      "steps":[{"type":"reply_comment","text":"Sent you a DM!"},
               {"type":"send_dm","text":"Your email?"},
               {"type":"wait_for_email","timeoutHours":24,"invalidReply":"Try again"},
               {"type":"send_dm","text":"https://example.com/pricing"}]}');
UPDATE automations SET active_version = 1;
INSERT INTO inbound_events(account_id, participant, kind, object_id, occurred_at)
VALUES (:'account','alex','comment','c1',now()),
       (:'account','alex','comment','c2',now());
INSERT INTO runs(account_id,participant,trigger_id,automation_id,version,step,state)
VALUES (:'account','alex',1,1,1,1,'sending');
INSERT INTO inbound_events(account_id,participant,kind,object_id,occurred_at,run_id)
VALUES (:'account','alex','dm','early',now(),1),
       (:'account','alex','dm','old',now()-interval '2 hours',1),
       (:'account','alex','dm','second',now(),1);
DO $$
BEGIN
    BEGIN
        INSERT INTO runs(account_id,participant,trigger_id,automation_id,version,state)
        SELECT account_id,participant,2,1,1,'sending' FROM runs;
        RAISE EXCEPTION 'parallel run allowed';
    EXCEPTION WHEN unique_violation THEN NULL;
    END;
    BEGIN
        INSERT INTO inbound_events(account_id,participant,kind,object_id,occurred_at)
        SELECT account_id,participant,kind,object_id,occurred_at FROM inbound_events WHERE id=1;
        RAISE EXCEPTION 'duplicate accepted';
    EXCEPTION WHEN unique_violation THEN NULL;
    END;
    IF accept_email(1,3) THEN RAISE EXCEPTION 'premature resume'; END IF;
    UPDATE runs SET state='waiting',step=2,prompt_at=now()-interval '1 minute',
        deadline=now()+interval '1 day';
    IF accept_email(1,4) THEN RAISE EXCEPTION 'stale DM'; END IF;
    IF NOT accept_email(1,3) THEN RAISE EXCEPTION 'buffered DM lost'; END IF;
    IF accept_email(1,5) THEN RAISE EXCEPTION 'second resume'; END IF;
    UPDATE runs SET state='completed', completed_at=clock_timestamp();
    INSERT INTO runs(account_id,participant,trigger_id,automation_id,version,state,step,prompt_at,deadline)
    SELECT account_id,participant,2,1,1,'waiting',2,now()-interval '1 day',now()-interval '1 second'
    FROM runs WHERE id=1;
    INSERT INTO inbound_events(account_id,participant,kind,object_id,occurred_at,run_id)
    SELECT account_id,participant,'dm','late',now(),id FROM runs WHERE trigger_id=2;
    IF accept_email((SELECT id FROM runs WHERE trigger_id=2),
                    (SELECT id FROM inbound_events WHERE object_id='late'))
    THEN RAISE EXCEPTION 'expired run resumed'; END IF;
    IF (SELECT count(*) FROM outbound_actions) <> 1 OR
       NOT EXISTS (SELECT FROM outbound_actions WHERE run_id=1 AND step=3)
    THEN RAISE EXCEPTION 'wrong action'; END IF;
END $$;
-- Test a correction reply, equal timestamps and a mismatched explicit reference.
DO $$
DECLARE
    acct uuid := '00000000-0000-0000-0000-000000000001';
    rid bigint;
    eid bigint;
    aid bigint;
BEGIN
    SELECT id INTO STRICT rid FROM runs WHERE trigger_id=2;
    UPDATE runs SET prompt_at=now(),deadline=now()+interval '1 hour' WHERE id=rid;
    INSERT INTO outbound_actions(run_id,step,purpose,status,provider_id)
    VALUES (rid,1,'send','sent','prompt'),(rid,2,'correction','sent','correction');
    INSERT INTO inbound_events(account_id,participant,kind,object_id,occurred_at,run_id)
    VALUES (acct,'alex','dm','reply',now(),rid) RETURNING id INTO eid;
    IF accept_email(rid,eid) THEN RAISE EXCEPTION 'ambiguous timestamp'; END IF;
    UPDATE inbound_events SET reply_to_message_id='other',occurred_at=now()+interval '1 second' WHERE id=eid;
    IF accept_email(rid,eid) THEN RAISE EXCEPTION 'wrong thread'; END IF;
    UPDATE inbound_events SET reply_to_message_id='correction' WHERE id=eid;
    IF NOT accept_email(rid,eid) THEN RAISE EXCEPTION 'correction reply lost'; END IF;
    UPDATE outbound_actions SET status='failed', attempts=5 WHERE run_id=rid AND step=3 RETURNING id INTO aid;
    UPDATE runs SET state='failed' WHERE id=rid;
    INSERT INTO dead_letters(action_id,reason,attempts) VALUES (aid,'rejected',5);
    BEGIN
        INSERT INTO dead_letters(action_id,reason,attempts) VALUES (aid,'rejected',5);
        RAISE EXCEPTION 'duplicate open dead letter';
    EXCEPTION WHEN unique_violation THEN NULL;
    END;
END $$;

-- One active run, ten distinct queued rules and a rejected eleventh.
INSERT INTO automations(account_id) SELECT :'account' FROM generate_series(1,11);
INSERT INTO automation_versions
SELECT a.id,1,v.definition FROM automations a CROSS JOIN automation_versions v
WHERE a.id>1 AND v.automation_id=1;
UPDATE automations SET active_version=1;
DO $$
DECLARE
    acct uuid := '00000000-0000-0000-0000-000000000001';
    eid bigint;
    i integer;
BEGIN
    FOR i IN 1..12 LOOP
        INSERT INTO inbound_events(account_id,participant,kind,object_id,occurred_at)
        VALUES (acct,'sam','comment','post-'||i,now()) RETURNING id INTO eid;
        IF i=1 THEN
            INSERT INTO runs(account_id,participant,trigger_id,automation_id,version,state)
            VALUES (acct,'sam',eid,1,1,'sending');
        ELSIF i<=11 THEN
            INSERT INTO runs(account_id,participant,trigger_id,automation_id,version,state,queue_slot,queued_at)
            VALUES (acct,'sam',eid,i,1,'queued',i-1,now());
        END IF;
    END LOOP;
    BEGIN
        INSERT INTO runs(account_id,participant,trigger_id,automation_id,version,state)
        VALUES (acct,'sam',eid,12,1,'sending');
        RAISE EXCEPTION 'parallel campaigns allowed in one dialog';
    EXCEPTION WHEN unique_violation THEN NULL;
    END;
    BEGIN
        INSERT INTO runs(account_id,participant,trigger_id,automation_id,version,state,queue_slot,queued_at)
        VALUES (acct,'sam',eid,12,1,'queued',11,now());
        RAISE EXCEPTION 'eleventh slot allowed';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
    BEGIN
        INSERT INTO runs(account_id,participant,trigger_id,automation_id,version,state,queue_slot,queued_at)
        VALUES (acct,'sam',eid,12,1,'queued',1,now());
        RAISE EXCEPTION 'slot reused while occupied';
    EXCEPTION WHEN unique_violation THEN NULL;
    END;
    UPDATE runs SET queued_at=now()-interval '24 hours' WHERE queue_slot=1;
    PERFORM expire_queue(acct,'sam');
    IF (SELECT count(*) FROM runs WHERE state='queued') <> 9 OR
       NOT EXISTS (SELECT FROM runs WHERE participant='sam' AND automation_id=2
                    AND state='expired' AND queue_slot IS NULL)
    THEN RAISE EXCEPTION 'queue expiry'; END IF;
    FOREACH i IN ARRAY ARRAY[1,3] LOOP
        BEGIN
            INSERT INTO runs(account_id,participant,trigger_id,automation_id,version,state,queue_slot,queued_at)
            VALUES (acct,'sam',eid,i,1,'queued',1,now());
            RAISE EXCEPTION 'repeat produced a second live run';
        EXCEPTION WHEN unique_violation THEN NULL;
        END;
    END LOOP;
    INSERT INTO runs(account_id,participant,trigger_id,automation_id,version,state,queue_slot,queued_at)
    VALUES (acct,'sam',eid,12,1,'queued',1,now());
    IF (SELECT automation_id FROM runs WHERE state='queued' ORDER BY queue_seq LIMIT 1) <> 3
    THEN RAISE EXCEPTION 'slot reuse broke FIFO'; END IF;
    INSERT INTO inbound_events(account_id,participant,kind,object_id,occurred_at,run_id,outcome)
    SELECT acct,'sam','comment','repeat',now(),id,'coalesced'
      FROM runs WHERE participant='sam' AND automation_id=3;
    IF NOT EXISTS (SELECT FROM inbound_events e JOIN runs r ON r.id=e.run_id
        WHERE e.object_id='repeat' AND e.id<>r.trigger_id AND r.state='queued')
    THEN RAISE EXCEPTION 'coalesced comment lost'; END IF;
    UPDATE runs SET state='cancelled',queue_slot=NULL WHERE participant='sam';
    UPDATE automations SET active_version=NULL,cancelled_through_version=1 WHERE id=12;
    BEGIN
        UPDATE automations SET active_version=1 WHERE id=12;
        RAISE EXCEPTION 'cancelled version reactivated';
    EXCEPTION WHEN check_violation THEN NULL;
    END;
END $$;
ROLLBACK;
