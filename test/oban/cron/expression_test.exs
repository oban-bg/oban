defmodule Oban.Cron.ExpressionTest do
  use Oban.Case, async: true

  use ExUnitProperties

  alias Oban.Cron.Expression, as: Expr

  describe "parse/1" do
    test "parsing expressions without raising an exception" do
      assert {:ok, _} = Expr.parse("* * * * *")
      assert {:ok, _} = Expr.parse("0 9 * * MON-FRI\n")
      assert {:error, %ArgumentError{}} = Expr.parse("* * * *")
    end
  end

  describe "parse!/1" do
    property "expressions with literals, wildcards, ranges, steps and lists are parsed" do
      check all minutes <- minutes(),
                hours <- hours(),
                days <- days(),
                months <- months(),
                weekdays <- weekdays(),
                spaces <- spaces() do
        spacing = IO.iodata_to_binary(spaces)

        [minutes, hours, days, months, weekdays]
        |> Enum.join(spacing)
        |> Expr.parse!()
      end
    end

    test "step ranges are calculated from the lower value of the range" do
      assert MapSet.new([0, 12]) == Expr.parse!("* 0/12 * * *").hours
      assert MapSet.new([1, 8, 15, 22]) == Expr.parse!("* 1/7 * * *").hours
      assert MapSet.new([1, 8]) == Expr.parse!("* 1-14/7 * * *").hours
    end

    test "parsing expressions that are out of bounds fails" do
      expressions = [
        "* * * *",
        "60 * * * *",
        "* 24 * * *",
        "* * 32 * *",
        "* * * 13 *",
        "* * * * 7",
        "*/0 * * * *",
        "ONE * * * *",
        "* * * jan *",
        "* * * * sun"
      ]

      for expression <- expressions do
        assert_raise ArgumentError, fn -> Expr.parse!(expression) end
      end
    end

    test "day/month combinations that can never align are rejected" do
      expressions = [
        "0 0 30 2 *",
        "0 0 31 4 *",
        "0 0 31 2,4,6,9,11 *",
        "0 0 30,31 FEB *"
      ]

      for expression <- expressions do
        assert_raise ArgumentError, fn -> Expr.parse!(expression) end
      end

      assert {:ok, _} = Expr.parse("0 0 30 2,4 *")
      assert {:ok, _} = Expr.parse("0 0 29 2 *")
    end

    test "ranges with bounds outside the field are rejected before expansion" do
      expressions = [
        "0-99999999 * * * *",
        "0-99999999/1 * * * *",
        "99999999/1 * * * *",
        "* 0-24 * * *",
        "* * 0-31 * *",
        "* * * 0-12 *",
        "* * * * 0-7"
      ]

      for expression <- expressions do
        assert_raise ArgumentError, fn -> Expr.parse!(expression) end
      end
    end
  end

  describe "now?/2" do
    property "literal values always match the current datetime" do
      check all minute <- integer(1..59),
                hour <- integer(1..23),
                day <- integer(2..28),
                month <- integer(2..12) do
        cron =
          [minute, hour, day, month, "*"]
          |> Enum.join(" ")
          |> Expr.parse!()

        datetime = %{DateTime.utc_now() | minute: minute, hour: hour, day: day, month: month}

        assert Expr.now?(cron, datetime)
        refute Expr.now?(cron, %{datetime | minute: minute - 1})
        refute Expr.now?(cron, %{datetime | hour: hour - 1})
        refute Expr.now?(cron, %{datetime | day: day - 1})
        refute Expr.now?(cron, %{datetime | month: month - 1})
      end
    end

    test "the @reboot special expression evaluates to now" do
      assert "@reboot" |> Expr.parse!() |> Expr.now?()
    end

    test "literal days of the week match the current datetime" do
      sunday_base = DateTime.from_naive!(~N[2020-03-15 22:00:00], "Etc/UTC")

      for day_of_week <- 0..6 do
        datetime = %{sunday_base | day: sunday_base.day + day_of_week}

        assert ("* * * * " <> to_string(day_of_week))
               |> Expr.parse!()
               |> Expr.now?(datetime)
      end
    end

    test "fixed hours only match the first pass through a repeated hour" do
      first = DateTime.shift_zone!(~U[2026-11-01 06:30:00Z], "America/Chicago")
      second = DateTime.shift_zone!(~U[2026-11-01 07:30:00Z], "America/Chicago")

      assert "30 1 * * *" |> Expr.parse!() |> Expr.now?(first)
      refute "30 1 * * *" |> Expr.parse!() |> Expr.now?(second)

      assert "30 * * * *" |> Expr.parse!() |> Expr.now?(first)
      assert "30 * * * *" |> Expr.parse!() |> Expr.now?(second)
    end

    test "fixed hours within a skipped hour match just after it" do
      before = DateTime.shift_zone!(~U[2026-03-08 07:59:00Z], "America/Chicago")
      after_ = DateTime.shift_zone!(~U[2026-03-08 08:00:00Z], "America/Chicago")

      refute "30 2 * * *" |> Expr.parse!() |> Expr.now?(before)
      assert "30 2 * * *" |> Expr.parse!() |> Expr.now?(after_)
      refute "30 2 * * *" |> Expr.parse!() |> Expr.now?(DateTime.add(after_, 1, :minute))

      refute "30 * * * *" |> Expr.parse!() |> Expr.now?(after_)
    end
  end

  describe "last_at/2" do
    defp last_at(expr, time) do
      expr
      |> Expr.parse!()
      |> Expr.last_at(time)
    end

    test "returning the system start time for @reboot" do
      time = DateTime.utc_now()
      last = last_at("@reboot", time)

      assert DateTime.after?(time, last)
    end

    test "calculating the last time a cron matched" do
      assert ~U[2024-11-21 00:54:00Z] == last_at("* * * * *", ~U[2024-11-21 00:55:00Z])
      assert ~U[2024-11-21 00:54:00Z] == last_at("*/2 * * * *", ~U[2024-11-21 00:55:00Z])
      assert ~U[2024-11-21 00:05:00Z] == last_at("5 * * * *", ~U[2024-11-21 00:06:00Z])
      assert ~U[2024-11-21 01:00:00Z] == last_at("0 1 * * *", ~U[2024-11-21 01:02:00Z])
      assert ~U[2024-11-21 02:00:00Z] == last_at("0 */2 * * *", ~U[2024-11-21 03:02:00Z])
      assert ~U[2024-11-01 00:00:00Z] == last_at("0 0 1 * *", ~U[2024-11-21 01:01:00Z])
      assert ~U[2024-09-05 02:00:00Z] == last_at("0 0-2 5 9 *", ~U[2024-11-21 01:01:00Z])
      assert ~U[2023-09-05 02:00:00Z] == last_at("0 0-2 5 9 *", ~U[2024-09-04 00:00:00Z])
      assert ~U[2022-09-05 01:00:00Z] == last_at("0 1 5 9 MON", ~U[2024-11-21 00:00:00Z])
    end

    test "calculating the last match across daylight saving changes" do
      assert ~U[2026-10-23 15:00:00Z] == last_at_utc("0 16 * * MON-FRI", ~U[2026-10-25 01:01:00Z])
      assert ~U[2026-10-24 23:00:00Z] == last_at_utc("0 0 * * *", ~U[2026-10-25 01:01:00Z])
      assert ~U[2026-03-28 09:00:00Z] == last_at_utc("0 9 * * *", ~U[2026-03-29 07:00:00Z])
    end

    test "calculating the last match within a repeated or skipped hour" do
      assert ~U[2026-10-25 00:30:00Z] == last_at_utc("30 * * * *", ~U[2026-10-25 00:40:00Z])
      assert ~U[2026-10-25 01:30:00Z] == last_at_utc("30 * * * *", ~U[2026-10-25 01:40:00Z])
      assert ~U[2026-03-29 01:00:00Z] == last_at_utc("30 1 * * *", ~U[2026-03-29 03:00:00Z])
      assert ~U[2026-03-29 00:30:00Z] == last_at_utc("30 * * * *", ~U[2026-03-29 01:10:00Z])
      assert ~U[2026-10-25 00:30:00Z] == last_at_utc("30 * * * *", ~U[2026-10-25 01:11:00Z])
    end

    test "calculating the last match for fixed hours within a repeated hour" do
      chicago = "America/Chicago"

      assert ~U[2026-11-01 06:30:00Z] ==
               last_at_utc("30 1 * * *", ~U[2026-11-01 06:40:00Z], chicago)

      assert ~U[2026-11-01 06:30:00Z] ==
               last_at_utc("30 1 * * *", ~U[2026-11-01 07:40:00Z], chicago)

      assert ~U[2026-11-01 06:30:00Z] ==
               last_at_utc("30 1 * * *", ~U[2026-11-01 07:11:00Z], chicago)
    end

    property "nothing runs between the last_at time and the given time" do
      check all minutes <- minutes(),
                hours <- hours(),
                time <- transition_time() do
        cron = Expr.parse!("#{minutes} #{hours} * * *")
        last = Expr.last_at(cron, time)

        assert Expr.now?(cron, last)
        assert DateTime.before?(last, time)
        refute cron |> Expr.next_at(last) |> DateTime.before?(time)
      end
    end

    property "the last_at time is always in the past" do
      check all minutes <- minutes(),
                hours <- hours(),
                days <- days(),
                months <- months() do
        assert [minutes, hours, days, months, "*"]
               |> Enum.join(" ")
               |> last_at("Etc/UTC")
               |> DateTime.before?(DateTime.utc_now())
      end
    end
  end

  describe "next_at/2" do
    defp next_at(expr, time) do
      expr
      |> Expr.parse!()
      |> Expr.next_at(time)
    end

    test "the next run for @reboot is unknown" do
      assert :unknown == next_at("@reboot", "Etc/UTC")
    end

    test "calculating the next time a cron will match" do
      assert ~U[2024-11-21 00:56:00Z] == next_at("* * * * *", ~U[2024-11-21 00:55:00Z])
      assert ~U[2024-11-21 00:56:00Z] == next_at("*/2 * * * *", ~U[2024-11-21 00:55:00Z])
      assert ~U[2024-11-21 01:05:00Z] == next_at("5 * * * *", ~U[2024-11-21 00:06:00Z])
      assert ~U[2024-11-21 13:00:00Z] == next_at("0 13 * * *", ~U[2024-11-21 01:02:00Z])
      assert ~U[2024-11-21 04:00:00Z] == next_at("0 */2 * * *", ~U[2024-11-21 03:02:00Z])
      assert ~U[2024-12-01 00:00:00Z] == next_at("0 0 1 * *", ~U[2024-11-21 01:01:00Z])
      assert ~U[2025-09-05 00:00:00Z] == next_at("0 0-2 5 9 *", ~U[2024-11-21 01:01:00Z])
      assert ~U[2024-09-05 00:00:00Z] == next_at("0 0-2 5 9 *", ~U[2024-09-04 00:00:00Z])
      assert ~U[2027-09-05 01:00:00Z] == next_at("0 1 5 9 SUN", ~U[2024-11-21 00:00:00Z])
    end

    test "calculating the next match across daylight saving changes" do
      assert ~U[2026-03-29 08:00:00Z] == next_at_utc("0 9 * * *", ~U[2026-03-28 12:00:00Z])
      assert ~U[2026-10-25 09:00:00Z] == next_at_utc("0 9 * * *", ~U[2026-10-24 12:00:00Z])
    end

    test "calculating the next match within a repeated or skipped hour" do
      assert ~U[2026-10-25 00:30:00Z] == next_at_utc("30 * * * *", ~U[2026-10-25 00:10:00Z])
      assert ~U[2026-10-25 01:30:00Z] == next_at_utc("30 * * * *", ~U[2026-10-25 01:10:00Z])
      assert ~U[2026-03-29 01:00:00Z] == next_at_utc("30 1 * * *", ~U[2026-03-29 00:10:00Z])
      assert ~U[2026-03-29 01:30:00Z] == next_at_utc("30 * * * *", ~U[2026-03-29 00:40:00Z])
      assert ~U[2026-10-25 01:30:00Z] == next_at_utc("30 * * * *", ~U[2026-10-25 00:40:00Z])
      assert ~U[2026-03-29 01:00:00Z] == next_at_utc("30 1 * * *", ~U[2026-03-29 00:59:00Z])
    end

    test "calculating the next match for fixed hours within a repeated hour" do
      chicago = "America/Chicago"

      assert ~U[2026-11-01 06:30:00Z] ==
               next_at_utc("30 1 * * *", ~U[2026-11-01 06:10:00Z], chicago)

      assert ~U[2026-11-02 07:30:00Z] ==
               next_at_utc("30 1 * * *", ~U[2026-11-01 06:40:00Z], chicago)

      assert ~U[2026-11-02 07:30:00Z] ==
               next_at_utc("30 1 * * *", ~U[2026-11-01 07:10:00Z], chicago)
    end

    property "nothing runs between the given time and the next_at time" do
      check all minutes <- minutes(),
                hours <- hours(),
                time <- transition_time() do
        cron = Expr.parse!("#{minutes} #{hours} * * *")
        next = Expr.next_at(cron, time)

        assert Expr.now?(cron, next)
        assert DateTime.after?(next, time)
        refute cron |> Expr.last_at(next) |> DateTime.after?(time)
      end
    end

    property "the next_at time is always in the future" do
      check all minutes <- minutes(),
                hours <- hours(),
                days <- days(),
                months <- months() do
        assert [minutes, hours, days, months, "*"]
               |> Enum.join(" ")
               |> next_at("Etc/UTC")
               |> DateTime.after?(DateTime.utc_now())
      end
    end
  end

  defp last_at_utc(expr, utc, zone \\ "Europe/London") do
    in_zone(utc, zone, &last_at(expr, &1))
  end

  defp next_at_utc(expr, utc, zone \\ "Europe/London") do
    in_zone(utc, zone, &next_at(expr, &1))
  end

  defp in_zone(utc, zone, fun) do
    utc
    |> DateTime.shift_zone!(zone)
    |> fun.()
    |> DateTime.shift_zone!("Etc/UTC")
  end

  defp transition_time do
    transitions = [
      {"America/Chicago", ~U[2026-03-08 08:00:00Z]},
      {"America/Chicago", ~U[2026-11-01 07:00:00Z]},
      {"Europe/London", ~U[2026-03-29 01:00:00Z]},
      {"Europe/London", ~U[2026-10-25 01:00:00Z]},
      {"Australia/Lord_Howe", ~U[2026-04-04 15:00:00Z]},
      {"Australia/Lord_Howe", ~U[2026-10-03 15:30:00Z]}
    ]

    gen all {zone, transition} <- member_of(transitions),
            shift <- integer(-60..60) do
      transition
      |> DateTime.add(shift, :minute)
      |> DateTime.shift_zone!(zone)
    end
  end

  defp minutes, do: expression(0..59)

  defp hours, do: expression(0..23)

  defp days, do: expression(1..28)

  defp months do
    one_of([
      expression(1..12),
      constant("JAN"),
      constant("FEB"),
      constant("MAR"),
      constant("APR"),
      constant("MAY"),
      constant("JUN"),
      constant("JUL"),
      constant("AUG"),
      constant("SEP"),
      constant("OCT"),
      constant("NOV"),
      constant("DEC")
    ])
  end

  defp weekdays do
    one_of([
      expression(0..6),
      constant("MON"),
      constant("TUE"),
      constant("WED"),
      constant("THU"),
      constant("FRI"),
      constant("SAT"),
      constant("SUN")
    ])
  end

  defp spaces do
    list_of(one_of([constant(" "), constant("\t")]), min_length: 1)
  end

  defp expression(min..max//_) do
    gen all expr <-
              one_of([
                constant("*"),
                integer(min..max),
                map(integer(min..max), &"#{&1}/2"),
                map(integer((min + 1)..max), &"*/#{&1}"),
                map(integer(min..(max - 2)), &"#{&1}-#{&1 + 1}"),
                map(integer(min..(max - 3)), &"#{&1}-#{&1 + 2}/2"),
                list_of(integer(min..max), length: 1..10)
              ]) do
      expr
      |> List.wrap()
      |> Enum.join(",")
    end
  end
end
