defmodule ExecuteErrorPassthroughTest do
  # The rows_recv/4 hook (added for Aurora DSQL) catches an ErrorResponse that
  # arrives where rows were expected. It must hand the caller the error the
  # database sent, not a made-up 0A000. Callers decide what to do from the
  # code: EventStore maps unique_violation to :wrong_expected_version and
  # Commanded retries on it; Ecto turns it into a constraint error.
  use ExUnit.Case, async: true
  import Postgrex.TestHelper
  alias Postgrex, as: P

  setup context do
    opts = [
      database: "postgrex_test",
      backoff_type: :stop,
      prepare: context[:prepare] || :named,
      max_restarts: 0
    ]

    {:ok, pid} = P.start_link(opts)
    table = "passthrough_#{System.unique_integer([:positive])}"

    {:ok, _} =
      P.query(
        pid,
        "CREATE TABLE #{table} (stream_id bigint NOT NULL, stream_version bigint NOT NULL, " <>
          "note text, CONSTRAINT ix_#{table} UNIQUE (stream_id, stream_version))",
        []
      )

    {:ok, _} = P.query(pid, "INSERT INTO #{table} VALUES (1387, 10, 'first')", [])

    on_exit(fn ->
      {:ok, cleanup} = P.start_link(Keyword.put(opts, :prepare, :named))
      P.query(cleanup, "DROP TABLE IF EXISTS #{table}", [])
    end)

    {:ok, [pid: pid, options: opts, table: table]}
  end

  test "a duplicate key at execute reports unique_violation with its constraint", context do
    table = context[:table]

    assert %Postgrex.Error{postgres: postgres} =
             query("INSERT INTO #{table} VALUES ($1, $2, 'second')", [1387, 10])

    assert postgres.code == :unique_violation
    assert postgres.pg_code == "23505"
    assert postgres.constraint == "ix_#{table}"
    assert postgres.table == table
    assert postgres.message =~ "duplicate key value violates unique constraint"
    assert postgres.detail =~ "(1387, 10)"
  end

  @tag prepare: :unnamed
  test "the same holds with unnamed prepares, as the Aurora DSQL pools use", context do
    table = context[:table]

    assert %Postgrex.Error{postgres: %{code: :unique_violation, constraint: constraint}} =
             query("INSERT INTO #{table} VALUES ($1, $2, 'second')", [1387, 10])

    assert constraint == "ix_#{table}"
  end

  test "a NOT NULL violation at execute reports not_null_violation with its column", context do
    table = context[:table]

    assert %Postgrex.Error{postgres: postgres} =
             query("INSERT INTO #{table} (stream_id, note) VALUES ($1, 'x')", [1])

    assert postgres.code == :not_null_violation
    assert postgres.column == "stream_version"
  end

  test "a real 0A000 from the database keeps its own code and message", context do
    # What Aurora DSQL sends for an unsupported statement, raised here by hand.
    assert %Postgrex.Error{postgres: postgres} =
             query(
               "DO $$ BEGIN RAISE EXCEPTION 'multiple ddl statements are not supported' " <>
                 "USING ERRCODE = '0A000'; END $$",
               []
             )

    assert postgres.code == :feature_not_supported
    assert postgres.pg_code == "0A000"
    assert postgres.message == "multiple ddl statements are not supported"
  end
end
