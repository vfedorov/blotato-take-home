-- account_id identifies one connected account globally across tenants and platforms.
CREATE TABLE automations (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    account_id uuid NOT NULL,
    priority integer NOT NULL DEFAULT 0,
    active_version integer,
    cancelled_through_version integer NOT NULL DEFAULT 0 CHECK (cancelled_through_version >= 0),
    CHECK (active_version IS NULL OR active_version > cancelled_through_version),
    UNIQUE (account_id, id)
);

CREATE TABLE automation_versions (
    automation_id bigint NOT NULL REFERENCES automations,
    version integer NOT NULL CHECK (version > 0),
    definition jsonb NOT NULL CHECK (
        (jsonb_typeof(definition->'steps') = 'array'
         AND jsonb_array_length(definition->'steps') > 0
         AND definition->'trigger'->>'type' = 'comment') IS TRUE
    ),
    PRIMARY KEY (automation_id, version)
);
ALTER TABLE automations ADD FOREIGN KEY (id, active_version)
    REFERENCES automation_versions (automation_id, version);

CREATE TABLE inbound_events (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    account_id uuid NOT NULL,
    participant text NOT NULL,
    kind text NOT NULL CHECK (kind IN ('comment','dm')),
    object_id text NOT NULL,
    occurred_at timestamptz NOT NULL,
    received_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    body text,
    reply_to_message_id text,
    outcome text,
    UNIQUE (account_id, kind, object_id),
    UNIQUE (account_id, participant, id)
);
CREATE INDEX inbox_pending ON inbound_events (id) WHERE outcome IS NULL;

CREATE SEQUENCE admission_order;
CREATE TABLE runs (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    account_id uuid NOT NULL,
    participant text NOT NULL,
    trigger_id bigint NOT NULL UNIQUE,
    automation_id bigint NOT NULL,
    version integer NOT NULL,
    step integer NOT NULL DEFAULT 0 CHECK (step >= 0),
    state text NOT NULL CHECK (state IN
        ('queued','sending','waiting','review','completed','expired','failed','cancelled')),
    completed_at timestamptz,
    CHECK ((state = 'completed') = (completed_at IS NOT NULL)),
    -- Slots enforce capacity. A separate sequence preserves FIFO when slots are reused.
    queue_slot smallint CHECK (queue_slot BETWEEN 1 AND 10),
    queue_seq bigint NOT NULL DEFAULT nextval('admission_order'),
    queued_at timestamptz,
    CHECK ((state = 'queued') = (queue_slot IS NOT NULL)),
    CHECK (state <> 'queued' OR queued_at IS NOT NULL),
    UNIQUE (account_id, participant, queue_slot),
    prompt_at timestamptz,
    deadline timestamptz,
    CHECK (state <> 'waiting' OR
        (prompt_at IS NOT NULL AND deadline IS NOT NULL AND deadline > prompt_at)),
    FOREIGN KEY (account_id, participant, trigger_id)
        REFERENCES inbound_events (account_id, participant, id),
    FOREIGN KEY (account_id, automation_id) REFERENCES automations (account_id, id),
    FOREIGN KEY (automation_id, version) REFERENCES automation_versions,
    UNIQUE (account_id, participant, id)
);
CREATE UNIQUE INDEX one_active_dialog ON runs (account_id, participant)
    WHERE state IN ('sending','waiting','review');
CREATE UNIQUE INDEX one_live_rule ON runs (account_id, participant, automation_id)
    WHERE state IN ('queued','sending','waiting','review');
CREATE INDEX dialog_fifo ON runs (account_id, participant, queue_seq) WHERE state = 'queued';
CREATE INDEX due_queue ON runs (queued_at) WHERE state = 'queued';
CREATE INDEX last_completion ON runs (account_id, participant, automation_id, completed_at DESC)
    WHERE state = 'completed';
CREATE INDEX due_waits ON runs (deadline) WHERE state = 'waiting';

ALTER TABLE inbound_events ADD COLUMN run_id bigint,
    ADD FOREIGN KEY (account_id, participant, run_id)
    REFERENCES runs (account_id, participant, id);
CREATE INDEX buffered_replies ON inbound_events (run_id, id)
    WHERE kind = 'dm' AND outcome IS NULL;

CREATE TABLE outbound_actions (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    run_id bigint NOT NULL REFERENCES runs,
    step integer NOT NULL CHECK (step >= 0),
    purpose text NOT NULL DEFAULT 'send' CHECK (purpose IN ('send','correction')),
    status text NOT NULL DEFAULT 'ready' CHECK (status IN
        ('ready','leased','sent','cancelled','failed','unknown')),
    attempts integer NOT NULL DEFAULT 0,
    available_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    lease_until timestamptz,
    lease_token uuid,
    provider_id text,
    error_code text,
    UNIQUE (run_id, step, purpose),
    CHECK ((status = 'leased') = (lease_until IS NOT NULL AND lease_token IS NOT NULL))
);
CREATE INDEX ready_actions ON outbound_actions (available_at, id) WHERE status = 'ready';
CREATE INDEX stale_leases ON outbound_actions (lease_until) WHERE status = 'leased';

CREATE TABLE dead_letters (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    action_id bigint NOT NULL REFERENCES outbound_actions,
    reason text NOT NULL,
    attempts integer NOT NULL CHECK (attempts > 0),
    opened_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    closed_at timestamptz,
    decision text CHECK (decision IN ('retry','discard')),
    operator_id text,
    decision_reason text,
    request_key text,
    CHECK ((closed_at IS NULL AND decision IS NULL AND operator_id IS NULL
            AND decision_reason IS NULL AND request_key IS NULL)
        OR (closed_at IS NOT NULL AND decision IS NOT NULL AND operator_id IS NOT NULL
            AND decision_reason IS NOT NULL AND request_key IS NOT NULL))
);
CREATE UNIQUE INDEX one_open_dead_letter ON dead_letters (action_id) WHERE closed_at IS NULL;

-- Caller holds the dialog lock. Run before admission, promotion and in the expiry sweep.
CREATE FUNCTION expire_queue(p_account uuid, p_participant text) RETURNS void
LANGUAGE sql AS $$
    UPDATE runs SET state = 'expired', queue_slot = NULL
     WHERE account_id = p_account AND participant = p_participant
       AND state = 'queued' AND queued_at <= statement_timestamp() - interval '24 hours'
$$;

-- Called after application validation, inside the inbox transaction.
-- The caller holds the event lock and records the outcome in that transaction.
CREATE FUNCTION accept_email(p_run bigint, p_event bigint) RETURNS boolean
LANGUAGE sql AS $$
    WITH advanced AS (
        UPDATE runs r
           SET state = 'sending', step = r.step + 1
          FROM inbound_events e
         WHERE r.id = p_run AND r.state = 'waiting'
           AND e.id = p_event AND e.run_id = r.id AND e.kind = 'dm'
           AND e.outcome IS NULL
           AND ((e.reply_to_message_id IS NULL AND e.occurred_at > r.prompt_at)
             OR EXISTS (
                 SELECT 1 FROM outbound_actions a
                  WHERE a.run_id = r.id AND a.status = 'sent'
                    AND a.provider_id = e.reply_to_message_id
                    AND ((a.step = r.step - 1 AND a.purpose = 'send')
                      OR (a.step = r.step AND a.purpose = 'correction'))
             ))
           AND clock_timestamp() < r.deadline
        RETURNING r.id, r.step
    ), queued AS (
        INSERT INTO outbound_actions (run_id, step)
        SELECT id, step FROM advanced RETURNING id
    )
    SELECT EXISTS (SELECT FROM queued)
$$;
