# elixir bench/summary.exs FILE...   medians (lowest..highest) over the rounds that bench/slot.exs wrote with --out
f = fn x -> :erlang.float_to_binary(x * 1.0, decimals: 0) end
cell = fn values ->
  sorted = Enum.sort(values)
  n = length(sorted)
  "#{f.((Enum.at(sorted, div(n - 1, 2)) + Enum.at(sorted, div(n, 2))) / 2)} (#{f.(hd(sorted))}..#{f.(List.last(sorted))})"
end

records =
  for file <- System.argv(), line <- File.stream!(file), do: line |> String.trim() |> Base.decode64!() |> :erlang.binary_to_term()

for {{kind, vm}, group} <- Enum.group_by(records, fn {kind, vm, _, _, _} -> {kind, vm} end) do
  IO.puts("\n#{kind}, #{vm}, milliseconds")

  columns =
    case kind do
      :slot ->
        [{"recover", & &1[:recover_ms]}, {"column p99", &get_in(&1, [:column, :p99])}, {"heap p50", &get_in(&1, [:heap, :p50])},
         {"heap p99", &get_in(&1, [:heap, :p99])}, {"ping p99", &get_in(&1, [:ping, :p99])}, {"urgent p99", &get_in(&1, [:urgent, :p99])}]

      :burst ->
        [{"all callers", & &1.burst_ms}, {"caller p50", & &1.latency.p50}, {"caller p99", & &1.latency.p99}]
    end

  IO.puts("| system | rounds | " <> Enum.map_join(columns, " | ", &elem(&1, 0)) <> " |")
  IO.puts("|---|---|" <> String.duplicate("---|", length(columns)))

  for {name, rows} <- Enum.group_by(group, &elem(&1, 3), &elem(&1, 4)) |> Enum.sort() do
    label = if is_tuple(name), do: "#{elem(name, 0)}, #{elem(name, 1)} invalid", else: "#{name}"
    # The idle run has probes only.
    cells = for {_, get} <- columns, values = Enum.map(rows, get), do: if(Enum.any?(values, &is_nil/1), do: "-", else: cell.(values))
    IO.puts("| #{label} | #{length(rows)} | " <> Enum.join(cells, " | ") <> " |")
  end
end
