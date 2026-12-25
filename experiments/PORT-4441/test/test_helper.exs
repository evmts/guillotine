ExUnit.start(timeout: 600_000)

defmodule Fixture do
  @moduledoc "Reads the subset of YAML that the KZG reference tests use. Raises on anything else."

  def files(op) do
    root = System.get_env("KZG_FIXTURES") || raise "set KZG_FIXTURES to the tests directory of c-kzg-4844"
    Path.wildcard(Path.join([root, op, "*", "*", "data.yaml"]))
  end

  @doc "Returns `{%{\"argument\" => value}, output}`."
  def read(file) do
    ["input:" | lines] = file |> File.read!() |> String.split("\n", trim: true) |> join_flow()
    {input, output} = Enum.split_while(lines, &(not String.starts_with?(&1, "output:")))

    args =
      input
      |> Enum.map(fn "  " <> line -> line end)
      |> Enum.chunk_while([], &by_key/2, fn acc -> {:cont, Enum.reverse(acc), []} end)
      |> Enum.reject(&(&1 == []))
      |> Map.new(&entry/1)

    {"output", value} = entry(output)
    {args, value}
  end

  # A flow list such as `[0, 1,` may continue on the next lines.
  defp join_flow([]), do: []

  defp join_flow([line, next | rest]) do
    if String.contains?(line, "[") and not String.contains?(line, "]"),
      do: join_flow([line <> " " <> String.trim(next) | rest]),
      else: [line | join_flow([next | rest])]
  end

  defp join_flow([line]), do: [line]

  defp by_key("- " <> _ = item, acc), do: {:cont, [item | acc]}
  defp by_key(key, []), do: {:cont, [key]}
  defp by_key(key, acc), do: {:cont, Enum.reverse(acc), [key]}

  defp entry([head | items]) do
    [key, inline] = String.split(head, ":", parts: 2)
    {key, value(String.trim(inline), items)}
  end

  defp value("", items) do
    if Enum.any?(items, &String.starts_with?(&1, "- - ")) do
      items
      |> Enum.chunk_while([], &by_sublist/2, fn acc -> {:cont, Enum.reverse(acc), []} end)
      |> Enum.reject(&(&1 == []))
    else
      Enum.map(items, fn "- " <> item -> scalar(item) end)
    end
  end

  defp value(inline, []), do: scalar(inline)

  defp by_sublist("- - " <> item, []), do: {:cont, [scalar(item)]}
  defp by_sublist("- - " <> item, acc), do: {:cont, Enum.reverse(acc), [scalar(item)]}
  defp by_sublist("  - " <> item, acc), do: {:cont, [scalar(item) | acc]}

  defp scalar("null"), do: nil
  defp scalar("true"), do: true
  defp scalar("false"), do: false
  defp scalar("[]"), do: []

  defp scalar("[" <> list),
    do: list |> String.trim_trailing("]") |> String.split([",", " "], trim: true) |> Enum.map(&String.to_integer/1)

  defp scalar("'0x" <> hex), do: hex |> String.trim_trailing("'") |> Base.decode16!(case: :mixed)
end

defmodule Sample do
  @moduledoc "Deterministic blobs with their commitments, cells and proofs, computed by the stock binding."

  def setup_path do
    System.get_env("CKZG_DIR", Path.expand("../../../lib/voltaire/lib/c-kzg-4844", __DIR__))
    |> Path.join("src/trusted_setup.txt")
  end

  def rows(count, settings) do
    for n <- 1..count do
      :rand.seed(:exsss, {n, 4441, 7})
      blob = for _ <- 1..4096, into: <<>>, do: <<0, :rand.bytes(31)::binary>>
      {:ok, commitment} = KZG.blob_to_kzg_commitment(blob, settings)
      {:ok, cells, proofs} = KZG.compute_cells_and_kzg_proofs(blob, settings)
      %{blob: blob, commitment: commitment, cells: List.to_tuple(cells), proofs: List.to_tuple(proofs)}
    end
  end

  @doc "The arguments that verify one data column: one cell of every blob."
  def column(rows, index) do
    {Enum.map(rows, & &1.commitment), Enum.map(rows, fn _ -> index end), Enum.map(rows, &elem(&1.cells, index)),
     Enum.map(rows, &elem(&1.proofs, index))}
  end
end
