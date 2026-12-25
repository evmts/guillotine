defmodule FixturesTest do
  @moduledoc "Every reference fixture, through the stock NIF and through the engine: same answers, same errors."
  use ExUnit.Case

  @args %{
    blob_to_kzg_commitment: ~w(blob),
    compute_kzg_proof: ~w(blob z),
    compute_blob_kzg_proof: ~w(blob commitment),
    verify_kzg_proof: ~w(commitment z y proof),
    verify_blob_kzg_proof: ~w(blob commitment proof),
    verify_blob_kzg_proof_batch: ~w(blobs commitments proofs),
    compute_cells: ~w(blob),
    compute_cells_and_kzg_proofs: ~w(blob),
    recover_cells_and_kzg_proofs: ~w(cell_indices cells),
    verify_cell_kzg_proof_batch: ~w(commitments cell_indices cells proofs)
  }

  setup_all do
    {:ok, settings} = KZG.load_trusted_setup(Sample.setup_path(), 0)
    start_supervised!({KZG.Engine, name: :fixtures, trusted_setup: Sample.setup_path()})
    {:ok, settings: settings}
  end

  for {op, names} <- @args do
    test "#{op}", %{settings: settings} do
      files = Fixture.files(unquote(to_string(op)))
      assert length(files) > 0

      for file <- files do
        {input, expected} = Fixture.read(file)
        args = for name <- unquote(names), do: Map.fetch!(input, name)
        # This one operation takes concatenated binaries instead of lists.
        args = if unquote(op) == :verify_blob_kzg_proof_batch, do: Enum.map(args, &IO.iodata_to_binary/1), else: args

        stock = apply(KZG, unquote(op), args ++ [settings])
        engine = apply(KZG.Engine, unquote(op), args ++ [:fixtures])
        assert agrees?(expected, engine), "#{file}: #{inspect(engine, limit: 5)}"
        assert engine == stock, "#{file}: the engine and the stock NIF differ"
      end

      IO.puts("  #{unquote(op)}: #{length(files)} fixtures")
    end
  end

  test "the comparison itself can fail" do
    refute agrees?(true, {:ok, false})
    refute agrees?(false, {:ok, true})
    refute agrees?(nil, {:ok, true})
    refute agrees?(<<1>>, {:ok, <<2>>})
    refute agrees?([<<1>>, <<2>>], {:ok, <<2>>, <<1>>})
    refute agrees?(true, {:error, :kzg_badargs})
  end

  defp agrees?(nil, result), do: match?({:error, _}, result)
  defp agrees?([first, second], result) when length([first, second]) == 2, do: result == {:ok, first, second}
  defp agrees?(expected, result), do: result == {:ok, expected}
end
