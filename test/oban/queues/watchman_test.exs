defmodule Oban.Queues.WatchmanTest do
  use Oban.Case, async: true

  alias Oban.Queues.Watchman

  describe "terminate/2" do
    test "safely shutting down with missing processes" do
      opts = [
        name: WatchmanTest,
        shutdown: 1_000,
        producer: Watchman.Producer
      ]

      start_supervised!({Watchman, opts})

      assert :ok = stop_supervised(Watchman)
    end

    test "waiting for a producer that is slow to acknowledge shutdown" do
      ref = :telemetry_test.attach_event_handlers(self(), [[:oban, :queue, :shutdown]])

      producer =
        spawn(fn ->
          receive do
            {:"$gen_call", {pid, _tag} = from, :shutdown} ->
              Process.sleep(5_100)
              GenServer.reply(from, :ok)
              send(pid, {:drained, "slow_shutdown"})
          end
        end)

      opts = [
        name: WatchmanTest,
        shutdown: 6_000,
        producer: producer,
        queue: "slow_shutdown"
      ]

      start_supervised!({Watchman, opts})

      assert :ok = stop_supervised(Watchman)

      assert_receive {_event, ^ref, %{elapsed: 0}, %{orphaned: [], queue: "slow_shutdown"}}
    end
  end
end
