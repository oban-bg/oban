defmodule Oban.Engines.BasicTest do
  use Oban.Case, async: false

  alias Oban.Engine

  test "inserting jobs with a custom prefix" do
    name = start_supervised_oban!(prefix: "private")

    Oban.insert!(name, Worker.new(%{ref: 1, action: "OK"}))

    assert [%Job{}] = Repo.all(Job, prefix: "private")
  end

  test "inserting unique jobs with a custom prefix" do
    name = start_supervised_oban!(prefix: "private")
    opts = [unique: [period: 60, fields: [:worker]]]

    Oban.insert!(name, Worker.new(%{ref: 1, action: "OK"}, opts))
    Oban.insert!(name, Worker.new(%{ref: 2, action: "OK"}, opts))

    assert [%Job{args: %{"ref" => 1}}] = Repo.all(Job, prefix: "private")
  end

  @tag :unboxed
  test "skipping concurrently retried jobs while pruning" do
    name = start_supervised_oban!(repo: UnboxedRepo, testing: :manual)
    conf = Oban.config(name)

    age = 30 * 86_400
    max_age = 7 * 86_400

    retried_jobs =
      for {state, field} <- [
            {"completed", :completed_at},
            {"cancelled", :cancelled_at},
            {"discarded", :discarded_at}
          ] do
        opts =
          Keyword.put(
            [state: state, scheduled_at: seconds_ago(age)],
            field,
            seconds_ago(age)
          )

        UnboxedRepo.insert!(Worker.new(%{state: state}, opts))
      end

    prunable_job =
      UnboxedRepo.insert!(
        Worker.new(%{state: "prunable"},
          state: "cancelled",
          scheduled_at: seconds_ago(age),
          cancelled_at: seconds_ago(age)
        )
      )

    parent = self()

    retry_task =
      Task.async(fn ->
        UnboxedRepo.transaction(fn ->
          %{rows: [[backend_pid]]} = UnboxedRepo.query!("SELECT pg_backend_pid()")

          for job <- retried_jobs do
            :ok = Oban.retry_job(name, job)
          end

          send(parent, {:locked, backend_pid})

          receive do
            :commit -> :ok
          after
            5_000 -> raise "timed out waiting for commit signal"
          end
        end)
      end)

    assert_receive {:locked, retry_backend_pid}

    prune_task =
      Task.async(fn ->
        Engine.prune_jobs(conf, Job, limit: 100, max_age: max_age)
      end)

    # Wait until prune either finishes (e.g. SKIP LOCKED) or blocks on the retry's row lock.
    prune_result = await_prune_or_lock_wait(prune_task, retry_backend_pid)

    send(retry_task.pid, :commit)
    assert {:ok, :ok} = Task.await(retry_task)

    assert {:ok, pruned} = prune_result || Task.await(prune_task)
    assert [%{id: prunable_id}] = pruned
    assert prunable_id == prunable_job.id

    for job <- retried_jobs do
      assert %Job{state: "available", completed_at: nil, cancelled_at: nil, discarded_at: nil} =
               UnboxedRepo.get(Job, job.id)
    end

    assert is_nil(UnboxedRepo.get(Job, prunable_job.id))
  end

  defp await_prune_or_lock_wait(prune_task, blocking_pid, attempts \\ 200) do
    case Task.yield(prune_task, 10) do
      {:ok, result} ->
        result

      nil ->
        %{rows: rows} =
          UnboxedRepo.query!(
            "SELECT 1 FROM pg_stat_activity WHERE $1 = ANY(pg_blocking_pids(pid))",
            [blocking_pid]
          )

        cond do
          rows != [] -> nil
          attempts > 0 -> await_prune_or_lock_wait(prune_task, blocking_pid, attempts - 1)
          true -> raise "timed out waiting for prune_jobs to finish or block on lock"
        end
    end
  end
end
