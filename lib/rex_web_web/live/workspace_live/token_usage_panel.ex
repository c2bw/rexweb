defmodule RexWebWeb.WorkspaceLive.TokenUsagePanel do
  @moduledoc """
  What the open token usage drawer shows, and its events.

  The only assign is `:token_usage_view`, which is `nil` while the drawer is closed. It
  changes only if something looks different. The answers of the hosts are private to the
  socket. The present rates and the list of hosts come from the snapshot that
  `TokenUsageRate` keeps, as the rates in the answers never expire.

  The drawer can be closed in many ways, so watching ends after the first render without it.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, put_private: 3]

  alias RexWeb.HostRegistry
  alias RexWeb.TokenUsage.{Chart, Service, Summary, Usage}
  alias RexWebWeb.WorkspaceLive.TokenUsageRate

  @events ["select_token_usage_range", "select_token_usage_host"]
  @preference "token_usage_range"
  @default_range "1h"
  @ranges Usage.ranges()

  @typedoc "Counts or a rate. A number is `nil` where zero may only mean that a reader fails."
  @type numbers :: %{atom() => number() | nil}

  @type row :: %{
          harness: String.t(),
          rate: numbers() | nil,
          counts: numbers() | nil,
          failing?: boolean()
        }

  @type model_row :: %{
          series: Chart.series(),
          label: String.t(),
          counts: numbers() | nil,
          failing?: boolean()
        }

  @typedoc """
  `missing` says whether the total lacks something: `:pending` if hosts are only slow.
  `without_models` are the hosts missing in `model_chart`, as their token_flow is too old.
  `chart_range` is the timeframe of both charts. That can be the one before, while `loading?`.
  `chart_failing?` says whether a reader failed that would count towards the chart.
  """
  @type view ::
          :no_host
          | :down
          | %{
              range: String.t(),
              host: :all | String.t(),
              hosts: [{id :: String.t(), name :: String.t()}],
              loading?: boolean(),
              rate: numbers() | nil,
              total: numbers() | nil,
              missing: :pending | :incomplete | nil,
              chart: Chart.t() | nil,
              model_chart: Chart.t() | nil,
              without_models: [String.t()],
              chart_range: String.t(),
              chart_failing?: boolean(),
              rows: [row()],
              model_rows: [model_row()],
              notes: [Summary.note()]
            }

  def events, do: @events

  def init(socket) do
    socket
    |> assign(:token_usage_view, nil)
    |> put_private(:token_usage_panel, nil)
    |> attach_hook(:token_usage_panel, :after_render, &close_unless_shown/1)
  end

  @doc "For a drawer that has just been opened."
  def open(%{private: %{token_usage_panel: %{}}} = socket), do: socket

  def open(socket) do
    range = HostRegistry.get_preference(@preference)
    range = if range in @ranges, do: range, else: @default_range

    panel = %{
      range: range,
      host: :all,
      by_host: %{},
      down?: false,
      monitor: nil,
      last: nil,
      # So that a model keeps its colour while the drawer is open.
      model_slots: %{}
    }

    socket |> put_private(:token_usage_panel, panel) |> watch()
  end

  defp close_unless_shown(%{assigns: %{active_panel: :token_usage}} = socket), do: socket
  defp close_unless_shown(%{private: %{token_usage_panel: nil}} = socket), do: socket

  defp close_unless_shown(socket) do
    Process.demonitor(socket.private.token_usage_panel.monitor, [:flush])
    Service.unwatch()
    socket |> put_private(:token_usage_panel, nil) |> assign(:token_usage_view, nil)
  end

  @doc "Shows what the newest snapshot says."
  def refresh(%{private: %{token_usage_panel: nil}} = socket), do: socket

  def refresh(socket) do
    {view, panel} = view(TokenUsageRate.snapshot(socket), socket.private.token_usage_panel)
    socket |> put_private(:token_usage_panel, panel) |> assign(:token_usage_view, view)
  end

  @doc "A new service knows no watchers."
  def service_started(%{private: %{token_usage_panel: nil}} = socket), do: socket
  def service_started(socket), do: watch(socket)

  # While the service is down, `watch/1` does nothing and the monitor fires at once.
  defp watch(%{private: %{token_usage_panel: panel}} = socket) do
    if panel.monitor, do: Process.demonitor(panel.monitor, [:flush])
    monitor = Process.monitor(Service)
    :ok = Service.watch(panel.range)
    panel = %{panel | monitor: monitor, down?: false, by_host: %{}}
    socket |> put_private(:token_usage_panel, panel) |> refresh()
  end

  def handle_info(
        {:token_usage, range, by_host},
        %{private: %{token_usage_panel: %{range: range} = panel}} = socket
      ) do
    results = Map.new(by_host, fn {id, entry} -> {id, entry.result} end)

    {:noreply,
     socket |> put_private(:token_usage_panel, %{panel | by_host: results}) |> refresh()}
  end

  def handle_info(
        {:DOWN, monitor, :process, _, _},
        %{private: %{token_usage_panel: %{monitor: monitor} = panel}} = socket
      ) do
    panel = %{panel | down?: true, by_host: %{}, last: nil}
    {:noreply, socket |> put_private(:token_usage_panel, panel) |> refresh()}
  end

  # For another timeframe, or for a drawer that is closed now.
  def handle_info(_message, socket), do: {:noreply, socket}

  def handle_event(_event, _params, %{private: %{token_usage_panel: nil}} = socket),
    do: {:noreply, socket}

  def handle_event("select_token_usage_range", %{"range" => range}, socket)
      when range in @ranges do
    panel = socket.private.token_usage_panel

    if range == panel.range do
      {:noreply, socket}
    else
      # If it can't be saved, it still counts for now.
      _ = HostRegistry.put_preference(@preference, range)
      {:noreply, socket |> put_private(:token_usage_panel, %{panel | range: range}) |> watch()}
    end
  end

  def handle_event("select_token_usage_host", %{"host" => id}, socket) when is_binary(id) do
    known? = Enum.any?(TokenUsageRate.snapshot(socket).hosts, &(&1.id == id))

    if known? or id == "" do
      host = if id == "", do: :all, else: id
      panel = %{socket.private.token_usage_panel | host: host, last: nil}
      {:noreply, socket |> put_private(:token_usage_panel, panel) |> refresh()}
    else
      {:noreply, socket}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  ## The view

  defp view(%{configured?: false}, panel), do: {:no_host, %{panel | host: :all, last: nil}}

  defp view(%{configured?: configured?}, %{down?: down?} = panel)
       when down? or configured? == :unknown,
       do: {:down, panel}

  defp view(snapshot, panel) do
    hosts = for host <- snapshot.hosts, do: {host.id, host.name}
    host = if List.keymember?(hosts, panel.host, 0), do: panel.host, else: :all
    panel = if host == panel.host, do: panel, else: %{panel | host: host, last: nil}

    entries = entries(snapshot.hosts, panel.by_host)
    summary = Summary.combine(entries, host)
    {pending, notes} = Enum.split_with(summary.notes, &match?(%{reason: :pending}, &1))
    loading? = is_nil(summary.totals) and pending != []

    # Those of the usage, and those of the present rates, which can be known earlier.
    failing =
      for(%{kind: :reader_failing, harness: harness} <- summary.notes, do: harness) ++
        Summary.failing_readers(entries, host)

    {model_chart, model_slots} =
      Chart.build_models(summary.model_bars, summary.bar_seconds, panel.model_slots)

    # What was drawn last stays until there are new numbers.
    shown =
      if loading?,
        do:
          panel.last ||
            %{
              range: panel.range,
              chart: nil,
              model_chart: nil,
              without_models: [],
              failing?: false,
              harnesses: []
            },
        else: %{
          range: panel.range,
          chart: Chart.build(summary.bars, summary.bar_seconds),
          model_chart: model_chart,
          without_models: summary.without_models,
          failing?: failing != [],
          harnesses: []
        }

    rows = rows(summary, failing, shown.harnesses)
    model_rows = model_rows(shown.model_chart, failing, loading?)

    view = %{
      range: panel.range,
      host: host,
      hosts: hosts,
      loading?: loading?,
      rate: Summary.known(summary.rates && summary.rates.all, failing != []),
      total: Summary.known(summary.totals && summary.totals.all, failing != []),
      missing: summary.totals && missing(notes, summary),
      chart: shown.chart,
      model_chart: shown.model_chart,
      without_models: shown.without_models,
      chart_range: shown.range,
      chart_failing?: shown.failing?,
      rows: rows,
      model_rows: model_rows,
      notes: if(loading?, do: notes, else: summary.notes)
    }

    last = if loading?, do: panel.last, else: %{shown | harnesses: Enum.map(rows, & &1.harness)}
    {view, %{panel | last: last, model_slots: model_slots}}
  end

  # The rates come from the snapshot, and only the results from the answers.
  defp entries(hosts, by_host) do
    Map.new(hosts, fn host ->
      entry = Map.take(host, [:name, :rates, :same_as, :failing_readers])
      {host.id, Map.put(entry, :result, Map.get(by_host, host.id, :pending))}
    end)
  end

  # `notes` are those of hosts that aren't pending. A clock that differs changes no total.
  defp missing(notes, %{complete?: complete?}) do
    cond do
      Enum.any?(notes, &(&1.kind in [:reader_failing, :store_failing, :importing])) -> :incomplete
      complete? -> nil
      Enum.any?(notes, &match?(%{counted?: false}, &1)) -> :incomplete
      true -> :pending
    end
  end

  # `kept` are the rows from before, which stay while new numbers are loading.
  defp rows(summary, failing, kept) do
    counts = by_harness(summary.totals)
    rates = by_harness(summary.rates)

    rows =
      for harness <-
            [counts, rates]
            |> Enum.flat_map(&Map.keys/1)
            |> Enum.concat(kept)
            |> Enum.uniq()
            |> Summary.order_harnesses() do
        %{
          harness: harness,
          rate: rates[harness],
          counts: counts[harness],
          failing?: harness in failing
        }
      end

    for row <- rows, row.failing? or row.harness in kept or used?(row) do
      %{
        row
        | rate: Summary.known(row.rate, row.failing?),
          counts: Summary.known(row.counts, row.failing?)
      }
    end
  end

  defp model_rows(nil, _failing, _loading?), do: []

  defp model_rows(%{models: models}, failing, loading?) when is_list(models) do
    for %{model: {harness, _}, series: series, label: label, counts: counts} <- models do
      failing? = harness in failing

      %{
        series: series,
        label: label,
        counts: unless(loading?, do: Summary.known(counts, failing?)),
        failing?: failing?
      }
    end
  end

  defp by_harness(nil), do: %{}
  defp by_harness(%{harnesses: harnesses}), do: Map.new(harnesses)

  defp used?(%{rate: rate, counts: counts}) do
    (rate != nil and rate.input + rate.output > 0) or
      (counts != nil and counts.usage + counts.cache_read > 0)
  end
end
