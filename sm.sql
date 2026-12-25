-- display sql monitor either online or historical
set long 1000000 linesize 4000 pagesize 0 head off feed off echo off termout off verify off trimspool on
set serveroutput on size unlimited format wrapped
repheader off

var sql_id varchar2(13)
exec :sql_id := '&1'

col rep_name new_value rep_name
select 'sqlmon_' || :sql_id rep_name from dual;

spool &rep_name..txt
set define off

DECLARE
    v_sql_id          VARCHAR2(13) := TRIM(:sql_id);
    v_mon_clob        CLOB;
    v_report_id       NUMBER;

    -- Line-by-line streaming variables (no temporary CLOBs)
    v_pos             PLS_INTEGER := 1;
    v_len             PLS_INTEGER;
    v_nl_pos          PLS_INTEGER;
    v_line            VARCHAR2(32767);
    v_in_sql_text     BOOLEAN := FALSE;
    v_in_binds        BOOLEAN := FALSE;
    v_in_plan         BOOLEAN := FALSE;
    v_plan_sep_cnt    PLS_INTEGER := 0;

    -- Parsed from SQL Monitor text
    v_obj_id          NUMBER;
    v_sub_id          NUMBER;
    v_plan_hash       NUMBER;
    v_bind_hex        VARCHAR2(32);
    v_bind_dec        VARCHAR2(60);
    v_val_cell        VARCHAR2(4000);

    -- Plan AF#S column lookup
    TYPE t_pred_tab IS TABLE OF VARCHAR2(6) INDEX BY PLS_INTEGER;
    v_pred_flags      t_pred_tab;
    v_plan_loaded     BOOLEAN := FALSE;
    v_pipe2           PLS_INTEGER;
    v_step_id         PLS_INTEGER;
    v_flag            VARCHAR2(6);
    v_cell            VARCHAR2(8);

    -- Plan Notes and Predicate lookup
    v_child_no        NUMBER;
    v_dbid            NUMBER;
    v_in_note         BOOLEAN := FALSE;
    v_pred_source     VARCHAR2(60);
    v_pred_header_out BOOLEAN := FALSE;

    FUNCTION decode_plsql(p_obj_id NUMBER, p_sub_id NUMBER) RETURN VARCHAR2 IS
        v_name VARCHAR2(400);
    BEGIN
        SELECT owner || '.' || object_name ||
               CASE WHEN procedure_name IS NOT NULL THEN '.' || procedure_name END
          INTO v_name
          FROM dba_procedures
         WHERE object_id     = p_obj_id
           AND subprogram_id = NVL(p_sub_id, 0)
           AND ROWNUM        = 1;

        RETURN v_name || ' (' || p_obj_id || ',' || NVL(p_sub_id, 0) || ')';
    EXCEPTION
        WHEN NO_DATA_FOUND THEN
            RETURN p_obj_id || ',' || NVL(p_sub_id, 0) || ' (UNKNOWN)';
    END decode_plsql;

    FUNCTION decode_timestamp_hex(p_hex VARCHAR2) RETURN VARCHAR2 IS
        v_hex  VARCHAR2(32) := UPPER(TRIM(p_hex));
        v_cent PLS_INTEGER;
        v_yr   PLS_INTEGER;
        v_mon  PLS_INTEGER;
        v_day  PLS_INTEGER;
        v_hr   PLS_INTEGER;
        v_min  PLS_INTEGER;
        v_sec  PLS_INTEGER;
        v_ns   NUMBER;
        v_res  VARCHAR2(60);
    BEGIN
        IF LENGTH(v_hex) NOT IN (14, 22) OR NOT REGEXP_LIKE(v_hex, '^[0-9A-F]+$') THEN
            RETURN p_hex;
        END IF;

        v_cent := TO_NUMBER(SUBSTR(v_hex,  1, 2), 'XX') - 100;
        v_yr   := TO_NUMBER(SUBSTR(v_hex,  3, 2), 'XX') - 100;
        v_mon  := TO_NUMBER(SUBSTR(v_hex,  5, 2), 'XX');
        v_day  := TO_NUMBER(SUBSTR(v_hex,  7, 2), 'XX');
        v_hr   := TO_NUMBER(SUBSTR(v_hex,  9, 2), 'XX') - 1;
        v_min  := TO_NUMBER(SUBSTR(v_hex, 11, 2), 'XX') - 1;
        v_sec  := TO_NUMBER(SUBSTR(v_hex, 13, 2), 'XX') - 1;

        v_res := LPAD(v_cent * 100 + v_yr, 4, '0') || '-' ||
                 LPAD(v_mon, 2, '0') || '-' ||
                 LPAD(v_day, 2, '0') || ' ' ||
                 LPAD(v_hr,  2, '0') || ':' ||
                 LPAD(v_min, 2, '0') || ':' ||
                 LPAD(v_sec, 2, '0');

        IF LENGTH(v_hex) = 22 THEN
            v_ns  := TO_NUMBER(SUBSTR(v_hex, 15, 8), 'XXXXXXXX');
            v_res := v_res || '.' || LPAD(v_ns, 9, '0');
        END IF;

        RETURN v_res;
    EXCEPTION
        WHEN OTHERS THEN
            RETURN p_hex;
    END decode_timestamp_hex;

    PROCEDURE load_plan_flags IS
    BEGIN
        IF v_plan_loaded THEN
            RETURN;
        END IF;
        v_plan_loaded := TRUE;

        SELECT MIN(child_number)
          INTO v_child_no
          FROM v$sql_plan
         WHERE sql_id = v_sql_id
           AND (v_plan_hash IS NULL OR plan_hash_value = v_plan_hash);

        IF v_child_no IS NOT NULL THEN
            FOR r IN (
                SELECT id,
                       CASE WHEN access_predicates IS NOT NULL THEN 'A' ELSE ' ' END ||
                       CASE WHEN filter_predicates IS NOT NULL THEN 'F' ELSE ' ' END ||
                       CASE WHEN NVL(search_columns, 0) > 0 THEN '#' || search_columns ELSE '  ' END AS afs
                  FROM v$sql_plan
                 WHERE sql_id       = v_sql_id
                   AND child_number = v_child_no
            ) LOOP
                v_pred_flags(r.id) := r.afs;
            END LOOP;
        ELSE
            SELECT dbid INTO v_dbid FROM v$database;

            IF v_plan_hash IS NULL THEN
                SELECT MAX(plan_hash_value)
                  INTO v_plan_hash
                  FROM dba_hist_sql_plan
                 WHERE dbid   = v_dbid
                   AND sql_id = v_sql_id;
            END IF;

            IF v_plan_hash IS NOT NULL THEN
                FOR r IN (
                    SELECT id,
                           CASE WHEN access_predicates IS NOT NULL THEN 'A' ELSE ' ' END ||
                           CASE WHEN filter_predicates IS NOT NULL THEN 'F' ELSE ' ' END ||
                           CASE WHEN NVL(search_columns, 0) > 0 THEN '#' || search_columns ELSE '  ' END AS afs
                      FROM dba_hist_sql_plan
                     WHERE dbid            = v_dbid
                       AND sql_id          = v_sql_id
                       AND plan_hash_value = v_plan_hash
                ) LOOP
                    v_pred_flags(r.id) := r.afs;
                END LOOP;
            END IF;
        END IF;
    END load_plan_flags;

    PROCEDURE print_wrapped(p_text VARCHAR2, p_width PLS_INTEGER := 180) IS
        v_rem VARCHAR2(32767) := p_text;
        v_cut PLS_INTEGER;
    BEGIN
        IF v_rem IS NULL OR LENGTH(v_rem) <= p_width THEN
            DBMS_OUTPUT.PUT_LINE(v_rem);
            RETURN;
        END IF;

        WHILE LENGTH(v_rem) > p_width LOOP
            v_cut := INSTR(SUBSTR(v_rem, 1, p_width + 1), ' ', -1);
            IF v_cut <= 1 THEN
                DBMS_OUTPUT.PUT_LINE(SUBSTR(v_rem, 1, p_width));
                v_rem := SUBSTR(v_rem, p_width + 1);
            ELSE
                DBMS_OUTPUT.PUT_LINE(SUBSTR(v_rem, 1, v_cut - 1));
                v_rem := LTRIM(SUBSTR(v_rem, v_cut + 1));
            END IF;
        END LOOP;

        IF v_rem IS NOT NULL THEN
            DBMS_OUTPUT.PUT_LINE(v_rem);
        END IF;
    END print_wrapped;

    PROCEDURE print_pred_header(p_source VARCHAR2) IS
    BEGIN
        IF NOT v_pred_header_out THEN
            DBMS_OUTPUT.PUT_LINE('');
            DBMS_OUTPUT.PUT_LINE('Predicate Information (identified by operation id):');
            DBMS_OUTPUT.PUT_LINE('---------------------------------------------------');
            DBMS_OUTPUT.PUT_LINE('Source: ' || p_source);
            DBMS_OUTPUT.PUT_LINE('');
            v_pred_header_out := TRUE;
        END IF;
    END print_pred_header;

BEGIN
    -- 1. Fetch SQL Monitor report (Online first, fallback to Historical AWR)
    v_mon_clob := DBMS_SQLTUNE.REPORT_SQL_MONITOR(
                      sql_id       => v_sql_id,
                      type         => 'TEXT',
                      report_level => 'ALL'
                  );

    IF v_mon_clob IS NULL OR DBMS_LOB.GETLENGTH(v_mon_clob) = 0 OR DBMS_LOB.INSTR(v_mon_clob, 'Global Information') = 0 THEN
        BEGIN
            SELECT report_id
              INTO v_report_id
              FROM (
                    SELECT report_id
                      FROM dba_hist_reports
                     WHERE component_name = 'sqlmonitor'
                       AND key1           = v_sql_id
                     ORDER BY generation_time DESC, report_id DESC
                   )
             WHERE ROWNUM = 1;

            v_mon_clob := DBMS_AUTO_REPORT.REPORT_REPOSITORY_DETAIL(
                              rid  => v_report_id,
                              type => 'TEXT'
                          );
        EXCEPTION
            WHEN NO_DATA_FOUND THEN
                DBMS_OUTPUT.PUT_LINE('No SQL Monitor report found in V$SQL_MONITOR or DBA_HIST_REPORTS for SQL_ID: ' || v_sql_id);
                RETURN;
        END;
    END IF;

    -- 2. Stream report line-by-line: decode PL/SQL IDs and TIMESTAMP binds, wrap SQL Text, inject AF#S plan column
    v_len := NVL(DBMS_LOB.GETLENGTH(v_mon_clob), 0);

    WHILE v_pos <= v_len LOOP
        v_nl_pos := DBMS_LOB.INSTR(v_mon_clob, CHR(10), v_pos);

        IF v_nl_pos = 0 THEN
            v_line := DBMS_LOB.SUBSTR(v_mon_clob, LEAST(32767, v_len - v_pos + 1), v_pos);
            v_pos  := v_pos + LEAST(32767, v_len - v_pos + 1);
        ELSIF (v_nl_pos - v_pos) > 32767 THEN
            v_line := DBMS_LOB.SUBSTR(v_mon_clob, 32767, v_pos);
            v_pos  := v_pos + 32767;
        ELSE
            v_line := DBMS_LOB.SUBSTR(v_mon_clob, v_nl_pos - v_pos, v_pos);
            v_pos  := v_nl_pos + 1;
        END IF;

        IF TRIM(v_line) = 'SQL Text' THEN
            v_in_sql_text := TRUE;
            v_in_binds    := FALSE;
            v_in_plan     := FALSE;
        ELSIF TRIM(v_line) = 'Binds' THEN
            v_in_sql_text := FALSE;
            v_in_binds    := TRUE;
            v_in_plan     := FALSE;
        ELSIF INSTR(v_line, 'SQL Plan Monitoring Details') > 0 THEN
            v_in_sql_text  := FALSE;
            v_in_binds     := FALSE;
            v_in_plan      := TRUE;
            v_plan_sep_cnt := 0;
            IF v_plan_hash IS NULL AND INSTR(v_line, 'Plan Hash Value=') > 0 THEN
                v_plan_hash := TO_NUMBER(REGEXP_SUBSTR(v_line, 'Plan Hash Value=\s*(\d+)', 1, 1, NULL, 1));
            END IF;
            load_plan_flags;
        ELSIF REGEXP_LIKE(v_line, '^(Global Information|Global Stats|Error)') THEN
            v_in_sql_text := FALSE;
            v_in_binds    := FALSE;
            v_in_plan     := FALSE;
        END IF;

        IF INSTR(v_line, 'PLSQL Entry Ids (Object/Subprogram)') > 0 THEN
            v_obj_id := TO_NUMBER(REGEXP_SUBSTR(v_line, ':\s*(\d+)\s*,\s*(\d+)', 1, 1, NULL, 1));
            v_sub_id := TO_NUMBER(REGEXP_SUBSTR(v_line, ':\s*(\d+)\s*,\s*(\d+)', 1, 1, NULL, 2));
            IF v_obj_id IS NOT NULL THEN
                v_line := REGEXP_REPLACE(v_line, '(:\s*)\d+\s*,\s*\d+', '\1' || decode_plsql(v_obj_id, v_sub_id), 1, 1);
            END IF;

        ELSIF INSTR(v_line, 'PLSQL Current Ids (Object/Subprogram)') > 0 THEN
            v_obj_id := TO_NUMBER(REGEXP_SUBSTR(v_line, ':\s*(\d+)\s*,\s*(\d+)', 1, 1, NULL, 1));
            v_sub_id := TO_NUMBER(REGEXP_SUBSTR(v_line, ':\s*(\d+)\s*,\s*(\d+)', 1, 1, NULL, 2));
            IF v_obj_id IS NOT NULL THEN
                v_line := REGEXP_REPLACE(v_line, '(:\s*)\d+\s*,\s*\d+', '\1' || decode_plsql(v_obj_id, v_sub_id), 1, 1);
            END IF;

        ELSIF v_plan_hash IS NULL AND INSTR(v_line, 'Plan Hash Value=') > 0 THEN
            v_plan_hash := TO_NUMBER(REGEXP_SUBSTR(v_line, 'Plan Hash Value=\s*(\d+)', 1, 1, NULL, 1));

        ELSIF v_in_binds AND REGEXP_LIKE(v_line, '\|\s*TIMESTAMP[^|]*\|\s*[0-9A-Fa-f]{14}([0-9A-Fa-f]{8})?\s*\|') THEN
            v_bind_hex := REGEXP_SUBSTR(v_line, '\|\s*TIMESTAMP[^|]*\|\s*([0-9A-Fa-f]{14}([0-9A-Fa-f]{8})?)\s*\|', 1, 1, NULL, 1);
            v_bind_dec := decode_timestamp_hex(v_bind_hex);
            v_val_cell := REGEXP_SUBSTR(v_line, '(\|\s*TIMESTAMP[^|]*\|\s*)([0-9A-Fa-f]{14}([0-9A-Fa-f]{8})?\s*)\|', 1, 1, NULL, 2);
            v_line     := REGEXP_REPLACE(
                              v_line,
                              '(\|\s*TIMESTAMP[^|]*\|\s*)[0-9A-Fa-f]{14}([0-9A-Fa-f]{8})?\s*\|',
                              '\1' || RPAD(v_bind_dec, GREATEST(LENGTH(v_val_cell), LENGTH(v_bind_dec) + 1)) || '|',
                              1, 1
                          );

        ELSIF v_in_plan THEN
            IF REGEXP_LIKE(v_line, '^=+$') THEN
                v_plan_sep_cnt := v_plan_sep_cnt + 1;
                v_line         := v_line || '=======';
                IF v_plan_sep_cnt = 3 THEN
                    v_in_plan := FALSE;
                END IF;
            ELSIF SUBSTR(v_line, 1, 1) = '|' THEN
                v_pipe2 := INSTR(v_line, '|', 2);
                IF v_pipe2 > 0 THEN
                    IF v_plan_sep_cnt = 1 THEN
                        IF INSTR(SUBSTR(v_line, 1, v_pipe2), 'Id') > 0 THEN
                            v_cell := ' Pred |';
                        ELSE
                            v_cell := ' AF#S |';
                        END IF;
                        v_line := SUBSTR(v_line, 1, v_pipe2) || v_cell || SUBSTR(v_line, v_pipe2 + 1);
                    ELSIF v_plan_sep_cnt = 2 THEN
                        v_step_id := TO_NUMBER(REGEXP_SUBSTR(SUBSTR(v_line, 1, v_pipe2), '(\d+)'));
                        IF v_step_id IS NOT NULL AND v_pred_flags.EXISTS(v_step_id) THEN
                            v_flag := v_pred_flags(v_step_id);
                        ELSE
                            v_flag := '    ';
                        END IF;
                        IF LENGTH(v_flag) <= 4 THEN
                            v_cell := ' ' || RPAD(v_flag, 4) || ' |';
                        ELSE
                            v_cell := ' ' || RPAD(v_flag, 5) || '|';
                        END IF;
                        v_line := SUBSTR(v_line, 1, v_pipe2) || v_cell || SUBSTR(v_line, v_pipe2 + 1);
                    END IF;
                END IF;
            END IF;
        END IF;

        IF v_in_sql_text THEN
            print_wrapped(v_line, 180);
        ELSE
            DBMS_OUTPUT.PUT_LINE(v_line);
        END IF;
    END LOOP;

    -- 3. Fetch and print Plan Notes first, then Predicate Information (V$SQL_PLAN first, fallback to AWR)
    load_plan_flags;

    IF v_child_no IS NOT NULL THEN
        -- 3a. Online Plan Notes
        BEGIN
            FOR n IN (
                SELECT plan_table_output
                  FROM TABLE(DBMS_XPLAN.DISPLAY_CURSOR(v_sql_id, v_child_no, 'BASIC +NOTE'))
            ) LOOP
                IF NOT v_in_note AND TRIM(n.plan_table_output) = 'Note' THEN
                    v_in_note := TRUE;
                    DBMS_OUTPUT.PUT_LINE('');
                END IF;
                IF v_in_note THEN
                    print_wrapped(n.plan_table_output, 180);
                END IF;
            END LOOP;
        EXCEPTION
            WHEN OTHERS THEN NULL;
        END;

        -- 3b. Online Predicate Information
        v_pred_source := 'V$SQL_PLAN (child_number=' || v_child_no || ', phv=' || NVL(TO_CHAR(v_plan_hash), 'ANY') || ')';

        FOR r IN (
            SELECT id, access_predicates, filter_predicates
              FROM v$sql_plan
             WHERE sql_id       = v_sql_id
               AND child_number = v_child_no
               AND (access_predicates IS NOT NULL OR filter_predicates IS NOT NULL)
             ORDER BY id
        ) LOOP
            print_pred_header(v_pred_source);
            IF r.access_predicates IS NOT NULL THEN
                print_wrapped(LPAD(r.id, 4) || ' - access(' || r.access_predicates || ')', 180);
            END IF;
            IF r.filter_predicates IS NOT NULL THEN
                print_wrapped(LPAD(r.id, 4) || ' - filter(' || r.filter_predicates || ')', 180);
            END IF;
        END LOOP;
    ELSIF v_plan_hash IS NOT NULL THEN
        -- 3a. AWR Plan Notes
        BEGIN
            FOR n IN (
                SELECT plan_table_output
                  FROM TABLE(DBMS_XPLAN.DISPLAY_AWR(v_sql_id, v_plan_hash, v_dbid, 'BASIC +NOTE'))
            ) LOOP
                IF NOT v_in_note AND TRIM(n.plan_table_output) = 'Note' THEN
                    v_in_note := TRUE;
                    DBMS_OUTPUT.PUT_LINE('');
                END IF;
                IF v_in_note THEN
                    print_wrapped(n.plan_table_output, 180);
                END IF;
            END LOOP;
        EXCEPTION
            WHEN OTHERS THEN NULL;
        END;

        -- 3b. AWR Predicate Information
        v_pred_source := 'DBA_HIST_SQL_PLAN (phv=' || v_plan_hash || ')';

        FOR r IN (
            SELECT id, access_predicates, filter_predicates
              FROM dba_hist_sql_plan
             WHERE dbid            = v_dbid
               AND sql_id          = v_sql_id
               AND plan_hash_value = v_plan_hash
               AND (access_predicates IS NOT NULL OR filter_predicates IS NOT NULL)
             ORDER BY id
        ) LOOP
            print_pred_header(v_pred_source);
            IF r.access_predicates IS NOT NULL THEN
                print_wrapped(LPAD(r.id, 4) || ' - access(' || r.access_predicates || ')', 180);
            END IF;
            IF r.filter_predicates IS NOT NULL THEN
                print_wrapped(LPAD(r.id, 4) || ' - filter(' || r.filter_predicates || ')', 180);
            END IF;
        END LOOP;
    END IF;
END;
/

set define on
spool off
set long 1000000 linesize 300 pagesize 1000 head on feed on echo on termout on verify on
host less -S &rep_name..txt
