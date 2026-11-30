defmodule MWTClient.Sandbox.MemoryTransfer do
  @moduledoc """
  The VM's memory's section of an export (`MWTClient.Transfer.Participant`):
  MWT's copy of it, the workspace's `optmem/` (`MWTClient.Sandbox.Memory`),
  every file of OptMem's it holds, so it moves to another machine or comes
  back from a backup. As the copy was at its last copy, at most a minute
  behind a VM that runs. Never more than its own import takes: a copy past
  that, made before MWT held it there, fails the export, and says why.

  Importing never touches the VM's own memory: it goes into the copy
  (`MWTClient.Sandbox.Memory.take_in/3`), and a VM whose memory is empty
  takes the copy at its next start. Merging loses nothing and is
  idempotent; a copy whose log went another way is kept beside it.
  """

  @behaviour MWTClient.Transfer.Participant

  alias MWTClient.Sandbox.{Memory, Workspace}

  @impl true
  def key, do: "agent_memory"

  @impl true
  def label, do: "The VM's memory"

  @impl true
  def version, do: 1

  @impl true
  def export(username) do
    root =
      case Workspace.locate(username) do
        {:ok, root} -> root
        _none -> nil
      end

    # Never a section its own import would refuse: the whole file would be.
    with {:ok, files} <- Memory.read_copy(root),
         {:ok, files} <- prepare(version(), %{files: files}),
         do: {:ok, %{files: files}}
  end

  @impl true
  def prepare(1, %{files: files}) when is_map(files) do
    if Enum.all?(files, fn {path, data} ->
         is_binary(path) and String.valid?(path) and Memory.copied_path?(path) and
           is_binary(data)
       end) do
      case files
           |> Map.new(fn {path, data} -> {path, byte_size(data)} end)
           |> Memory.check_limits() do
        :ok -> {:ok, files}
        {:error, over} -> {:error, "The VM's memory holds #{over}."}
      end
    else
      {:error, "The VM's memory holds a file that isn't one of OptMem's."}
    end
  end

  def prepare(1, _other), do: {:error, "The VM's memory isn't as an export holds it."}

  @impl true
  def describe(files) do
    case files["memory/LOG.txt"] do
      nil -> "No memory"
      log -> plural(Memory.memories(byte_size(log)))
    end
  end

  defp plural(1), do: "1 memory"
  defp plural(count), do: "#{count} memories"

  @impl true
  def merge(_username, files) when map_size(files) == 0, do: :ok

  def merge(username, files) do
    case Workspace.ensure(username) do
      {:ok, root} -> Memory.take_in(root, files, :merge)
      {:error, reason} -> {:error, Workspace.explain(reason)}
    end
  end

  @impl true
  def replace(username, files) do
    case {Workspace.locate(username), map_size(files)} do
      {:none, 0} ->
        :ok

      {{:ok, root}, _} ->
        Memory.take_in(root, files, :replace)

      _make_it ->
        case Workspace.ensure(username) do
          {:ok, root} -> Memory.take_in(root, files, :replace)
          {:error, reason} -> {:error, Workspace.explain(reason)}
        end
    end
  end
end
