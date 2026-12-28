defmodule RexWeb.TokenUsage.Service do
  @moduledoc """
  Asks the token_flow of every configured host and shares the answers with all tabs.

  The present rates (`/v1/now`) are always asked for, and the usage of a range only while a
  drawer watches it. Every request runs in a process of its own, so this one never waits
  for a host. After each event `advance/1` starts what is due and sends what has changed.

  ## Messages

  To subscribers of `topic/0`:

    * `:token_usage_started` - the service has (re)started and knows no watchers, so an
      open drawer calls `watch/1` again
    * `{:token_usage_snapshot, snapshot}` - something visible changed, at most once a second,
      or the rates stayed the same but would soon expire

  To watchers: `{:token_usage, range, by_host}`, see `RexWeb.TokenUsage.Summary`.

  After a crash nothing may arrive for a while. So that a viewer doesn't show old rates, it
  sets a timer for `snapshot.expires_at` (unless that is `nil`), and replaces that timer with
  each new snapshot. When it fires, the viewer shows `expire/2` of its snapshot instead, and
  sets a timer for the new `expires_at`:

      ms = max(snapshot.expires_at - System.monotonic_time(:millisecond), 0)
      Process.send_after(self(), :expire_token_usage, ms)

  The times are only valid on this node, and never go to the browser.

  A host is what the operator configured, a source is a URL with a token. Hosts with the
  same URL and token share a source. `RexWeb.TokenUsage.Scheduler` chooses whom to ask next.
  """

  use GenServer

  require Logger

  alias RexWeb.HostRegistry
  alias RexWeb.TokenUsage.{Client, Now, Reply, Scheduler, Secret, Settings, Summary, Usage}

  @topic "token_usage"
  @settings_topic "token_usage_settings"
  @ranges Usage.ranges()
  @call_timeout 5_000
  @unknown %{configured?: :unknown, rates: nil, expires_at: nil, hosts: []}

  @defaults [
    client: Client,
    registry: HostRegistry,
    topic: @topic,
    # Between two requests of one kind to one source, at most this long after failures.
    # `nil` asks for nothing but what `test/1` wants.
    interval_ms: 10_000,
    max_interval_ms: 60_000,
    client_timeout_ms: Client.default_timeout(),
    # The client keeps its own deadline. If it doesn't, it is killed this much later.
    grace_ms: 1_000,
    slow_ms: 1_000,
    max_rate_age_ms: 30_000,
    max_cache_age_ms: 10_000,
    drop_cache_ms: 60_000,
    broadcast_ms: 1_000,
    watcher_ms: 500,
    test_wait_ms: 20_000,
    settings_retry_ms: 1_000
  ]

  @type host :: %{
          id: String.t(),
          name: String.t(),
          state: :pending | {:ok, Now.t()} | {:error, Summary.reason()},
          rates: Reply.by_harness(Now.rate()) | nil,
          rates_until: integer() | nil,
          failing_readers: [String.t()],
          same_as: String.t() | nil
        }

  @typedoc "`expires_at` is the first of the `rates_until`, in milliseconds of monotonic time."
  @type snapshot :: %{
          configured?: boolean() | :unknown,
          rates: %{input: float() | nil, output: float() | nil} | nil,
          expires_at: integer() | nil,
          hosts: [host()]
        }

  @doc "The defaults of the options are in the source. `:name` is this module by default."
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @spec topic() :: String.t()
  def topic, do: @topic

  @doc """
  The present state of all configured hosts, without URLs and tokens. While the service is
  down, `configured?` is `:unknown`, which isn't the same as no host.

  `rates` holds what was fetched in the last 30 seconds, also if the host fails now, and is
  `nil` if there is nothing so new. `failing_readers` are the harnesses that couldn't be read
  at that time. The sum has `nil` instead of a zero while there is one.
  """
  @spec snapshot(GenServer.server()) :: snapshot()
  def snapshot(server \\ __MODULE__),
    do: call(server, :snapshot, @call_timeout, @unknown)

  @doc "The snapshot without the rates that are too old by now, for when no new one arrives."
  @spec expire(snapshot(), integer()) :: snapshot()
  def expire(snapshot, now \\ now_ms()) do
    hosts =
      Enum.map(snapshot.hosts, fn host ->
        if host.rates_until && host.rates_until <= now,
          do: %{host | rates: nil, rates_until: nil, failing_readers: []},
          else: host
      end)

    %{snapshot_of(hosts) | configured?: snapshot.configured?}
  end

  @doc """
  Sends the usage of this range to the calling process, now and after each change, until
  `unwatch/0`, another range or its end. A process watches one range at a time.
  """
  @spec watch(String.t(), GenServer.server()) :: :ok
  def watch(range, server \\ __MODULE__) when range in @ranges,
    do: call(server, {:watch, range}, @call_timeout, :ok)

  @spec unwatch(GenServer.server()) :: :ok
  def unwatch(server \\ __MODULE__), do: call(server, :unwatch, @call_timeout, :ok)

  @doc """
  Asks a token_flow once, with settings that needn't be saved, and returns the states of
  its readers and its store. This can take as long as two requests. `:service_down` means that nothing
  was asked, or that this service ended meanwhile.
  """
  @spec test(Settings.t(), GenServer.server()) ::
          {:ok, %{readers: Reply.by_harness(Reply.state()), store: Reply.state()}}
          | {:error, Summary.reason() | :service_down}
  def test(settings, server \\ __MODULE__)
  def test(%Settings{token: nil}, _server), do: {:error, :token_unreadable}

  # The service always answers in time, or ends.
  def test(%Settings{token: %Secret{}} = settings, server),
    do: call(server, {:test, settings}, :infinity, {:error, :service_down})

  defp call(server, message, timeout, otherwise) do
    GenServer.call(server, message, timeout)
  catch
    :exit, _ -> otherwise
  end

  ## Process

  @impl true
  def init(opts) do
    # Requests are linked, so that they end with this process.
    Process.flag(:trap_exit, true)
    enabled? = Application.get_env(:rex_web, :token_usage_poll_enabled, false)
    defaults = if enabled?, do: @defaults, else: Keyword.put(@defaults, :interval_ms, nil)
    config = opts |> Keyword.validate!(defaults) |> Map.new()
    # Before the settings are read, so that no change is missed.
    :ok = Phoenix.PubSub.subscribe(RexWeb.PubSub, @settings_topic)

    state = %{
      config: config,
      hosts: [],
      sources: %{},
      jobs: %{},
      tests: [],
      watchers: %{},
      ranges: %{},
      snapshot: nil,
      published: nil,
      published_at: nil,
      timer: nil
    }

    {:ok, state, {:continue, :start}}
  end

  @impl true
  def handle_continue(:start, state) do
    state = read_settings(state)
    broadcast(state, :token_usage_started)
    {:noreply, advance(state)}
  end

  @impl true
  def terminate(_reason, state),
    do: Enum.each(state.jobs, fn {pid, _} -> Process.exit(pid, :kill) end)

  @impl true
  def handle_call(:snapshot, _from, state), do: {:reply, build_snapshot(state, now_ms()), state}

  def handle_call({:watch, range}, {pid, _}, state) do
    now = now_ms()
    state = add_watcher(state, pid, range, now)
    send(pid, {:token_usage, range, by_host(state, range, now)})
    {:reply, :ok, advance(state)}
  end

  def handle_call(:unwatch, {pid, _}, state),
    do: {:reply, :ok, state |> remove_watcher(pid, now_ms()) |> advance()}

  def handle_call({:test, settings}, {pid, _} = from, state) do
    test = %{from: from, monitor: Process.monitor(pid), settings: settings, since: now_ms()}
    {:noreply, advance(%{state | tests: [test | state.tests]})}
  end

  @impl true
  def handle_info({:answer, pid, result}, state) when is_map_key(state.jobs, pid),
    do: {:noreply, state |> finish(pid, result) |> advance()}

  def handle_info({:DOWN, _, :process, pid, _}, state) when is_map_key(state.jobs, pid),
    do: {:noreply, state |> finish(pid, {:crashed, "stopped"}) |> advance()}

  def handle_info({:DOWN, monitor, :process, pid, _}, state) do
    state = state |> drop_test(monitor) |> remove_watcher(pid, now_ms())
    {:noreply, advance(state)}
  end

  def handle_info(:token_usage_settings_changed, state),
    do: {:noreply, state |> read_settings() |> advance()}

  def handle_info(:tick, state), do: {:noreply, advance(state)}
  # Late answers of requests that were stopped, and the ends of linked processes.
  def handle_info(_message, state), do: {:noreply, state}

  # Everything that depends on time happens here, and the timer is set for the next such event.
  defp advance(state) do
    now = now_ms()

    state
    |> stop_overdue(now)
    |> stop_unwatched(now)
    |> start_due(now)
    |> publish(now)
    |> send_to_watchers(now)
    |> drop_unwatched(now)
    |> set_timer(now)
  end

  # There is only ever one timer. A tick that was already on its way does no harm.
  defp set_timer(state, now) do
    if state.timer, do: Process.cancel_timer(state.timer)

    timer =
      case state |> events() |> Enum.filter(&(&1 > now)) |> Enum.min(fn -> nil end) do
        nil -> nil
        at -> Process.send_after(self(), :tick, at - now)
      end

    %{state | timer: timer}
  end

  defp events(%{config: config} = state) do
    List.flatten([
      for({_, job} <- state.jobs, do: job.kill_at),
      for(test <- state.tests, do: test.since + config.test_wait_ms),
      for({_, _, _, fetch} <- wanted(state), do: fetch.due_at),
      for({_, %{rates: {_, _, at}}} <- state.sources, do: at + config.max_rate_age_ms),
      publish_at(state) || [],
      for({_, range} <- state.ranges) do
        cond do
          range.unwatched_at -> range.unwatched_at + config.drop_cache_ms
          range.changed? -> range.sent_at + config.watcher_ms
          true -> []
        end
      end
    ])
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  ## Settings

  defp read_settings(%{config: config} = state) do
    hosts = HostRegistry.token_usage_hosts(config.registry)
    settings = Map.new(HostRegistry.list_token_usage(config.registry), &{&1.host_id, &1})
    apply_settings(state, hosts, settings, now_ms())
  catch
    # The reason isn't needed: if the registry ends, this process does too.
    :exit, _ ->
      Process.send_after(self(), :token_usage_settings_changed, config.settings_retry_ms)
      state
  end

  defp apply_settings(state, hosts, settings, now) do
    before = Map.new(state.hosts, &{&1.id, &1.source})

    # If a host changed between the two calls, the announcement of that is already coming.
    hosts =
      for host <- hosts, host.token == :unreadable or is_map_key(settings, host.id) do
        source = if host.token == :saved, do: source_key(settings[host.id])
        %{id: host.id, name: host.name, url: host.url, source: source}
      end

    first_with_url = hosts |> Enum.reverse() |> Map.new(&{&1.url, &1.id})

    hosts =
      Enum.map(hosts, fn host ->
        first = first_with_url[host.url]
        Map.put(host, :same_as, if(first != host.id, do: first))
      end)

    sources =
      for %{source: source, id: id} <- hosts, source != nil, reduce: %{} do
        acc ->
          current = acc[source] || state.sources[source]
          changed? = before[id] != source

          Map.put(
            acc,
            source,
            cond do
              is_nil(current) -> new_source(state, settings[id], now)
              # Somebody has just saved this, so it isn't left waiting after failures.
              changed? -> retry_now(current, now)
              true -> current
            end
          )
      end

    outdated = for {pid, %{source: source}} <- state.jobs, source && !sources[source], do: pid
    state = Enum.reduce(outdated, state, &(&2 |> stop_job(&1) |> elem(1)))
    ranges = Map.new(state.ranges, fn {name, range} -> {name, %{range | changed?: true}} end)
    %{state | hosts: hosts, sources: sources, ranges: ranges}
  end

  # The token stays a `Secret`, so that no key shows it. Equal secrets are equal terms.
  defp source_key(settings), do: {settings.url, settings.token}

  defp new_source(state, settings, now) do
    fetches = for range <- [:now | Map.keys(state.ranges)], into: %{}, do: {range, new_fetch(now)}
    # `quick?` is nil until the first answer.
    %{settings: settings, quick?: nil, rates: nil, fetches: fetches}
  end

  defp new_fetch(now), do: %{result: :pending, at: nil, due_at: now, failures: 0}

  defp retry_now(source, now) do
    fetches =
      Map.new(source.fetches, fn
        {kind, %{failures: 0} = fetch} -> {kind, fetch}
        {kind, fetch} -> {kind, %{fetch | due_at: now, failures: 0}}
      end)

    %{source | fetches: fetches}
  end

  defp failing?(source), do: match?({:error, _}, source.fetches.now.result)

  ## Requests

  defp stop_overdue(state, now) do
    overdue = for {pid, job} <- state.jobs, job.kill_at <= now, do: pid
    state = Enum.reduce(overdue, state, &finish(&2, &1, {:error, :timeout}))

    {late, waiting} =
      Enum.split_with(state.tests, &(&1.since + state.config.test_wait_ms <= now))

    Enum.each(late, &answer_test(&1, {:error, :timeout}))
    %{state | tests: waiting}
  end

  # A range that nobody watches any more would keep its URL from one that somebody waits for.
  defp stop_unwatched(state, now) do
    waiting =
      for {_, source, kind, fetch} <- wanted(state), kind != :now, fetch.due_at <= now do
        source.settings.url
      end

    unwatched =
      for {pid, %{test: nil, kind: kind, url: url}} <- state.jobs,
          kind != :now and not watched?(state, kind) and url in waiting,
          do: pid

    Enum.reduce(unwatched, state, &(&2 |> stop_job(&1) |> elem(1)))
  end

  defp start_due(state, now) do
    case next_request(state, now) do
      nil -> state
      request -> state |> start(request, now) |> start_due(now)
    end
  end

  defp next_request(state, now) do
    Scheduler.next(
      %{
        sources: asked_sources(state),
        watched: watched(state),
        tests: state.tests,
        running: Map.values(state.jobs),
        slow_ms: state.config.slow_ms,
        head_start_ms: state.config.max_interval_ms
      },
      now
    )
  end

  defp wanted(state), do: Scheduler.wanted(asked_sources(state), watched(state))

  defp asked_sources(%{config: %{interval_ms: nil}}), do: %{}
  defp asked_sources(state), do: state.sources

  defp start(%{config: config} = state, request, now) do
    service = self()
    %{settings: settings, kind: kind} = request

    {pid, monitor} =
      Process.spawn(
        fn -> send(service, {:answer, self(), ask(config, settings, kind)}) end,
        [:link, :monitor]
      )

    job = %{
      monitor: monitor,
      url: settings.url,
      kind: kind,
      source: request.source,
      test: request.test,
      slow?: request.slow?,
      started_at: now,
      kill_at: now + config.client_timeout_ms + config.grace_ms
    }

    tests = if request.test, do: List.delete(state.tests, request.test), else: state.tests
    %{state | jobs: Map.put(state.jobs, pid, job), tests: tests}
  end

  # Runs in the process of the request. The message of an error could hold the settings, so
  # only its kind leaves this process, and a crash report is never written.
  defp ask(config, settings, kind) do
    opts = [timeout: config.client_timeout_ms]

    result =
      if kind == :now,
        do: config.client.now(settings, opts),
        else: config.client.usage(settings, kind, opts)

    case {kind, result} do
      {:now, {:ok, %Now{}}} -> result
      {range, {:ok, %Usage{range: range}}} -> result
      {_, {:error, reason}} when is_atom(reason) -> result
    end
  catch
    :error, reason ->
      %module{} = Exception.normalize(:error, reason, __STACKTRACE__)
      {:crashed, inspect(module)}

    kind, _reason ->
      {:crashed, Atom.to_string(kind)}
  end

  defp stop_job(state, pid) do
    {job, jobs} = Map.pop!(state.jobs, pid)
    Process.demonitor(job.monitor, [:flush])
    Process.exit(pid, :kill)
    {job, %{state | jobs: jobs}}
  end

  defp finish(state, pid, result) do
    now = now_ms()
    {job, state} = stop_job(state, pid)
    result = without_crash(state, job, result)

    if job.test do
      answer_test(
        job.test,
        with({:ok, now} <- result, do: {:ok, Map.take(now, [:readers, :store])})
      )

      state
    else
      quick? = result != {:error, :timeout} and now - job.started_at < state.config.slow_ms
      source = %{state.sources[job.source] | quick?: quick?}
      source = record(state.config, source, job, result, now)
      state = put_in(state.sources[job.source], source)
      if job.kind == :now, do: state, else: mark_changed(state, job.kind)
    end
  end

  defp without_crash(state, job, {:crashed, what}) do
    asked =
      case for(%{source: source, id: id} <- state.hosts, source && source == job.source, do: id) do
        [] -> "a tested host"
        ids -> "host " <> Enum.join(ids, ", ")
      end

    Logger.warning("Asking token_flow of #{asked} crashed (#{what})")
    {:error, :unavailable}
  end

  defp without_crash(_state, _job, result), do: result

  # Nobody wants this range any more, and it was dropped.
  defp record(_config, source, %{kind: kind}, _, _) when not is_map_key(source.fetches, kind),
    do: source

  defp record(config, source, job, result, now) do
    failures = if match?({:ok, _}, result), do: 0, else: source.fetches[job.kind].failures + 1

    # The first retry comes at the usual time. If it came later, one missed reply could
    # already take a host's last rate out of the sum.
    wait = config.interval_ms * Integer.pow(2, failures |> Kernel.-(1) |> max(0) |> min(20))
    # After a slow success the wait starts at its end. Else the rates of a slow host would be
    # overdue all the time, and its usage would never get a turn.
    slow_success? = failures == 0 and not source.quick?
    since = if slow_success?, do: now, else: job.started_at
    due_at = since + min(wait, max(config.max_interval_ms, config.interval_ms))
    fetch = %{result: result, at: now, due_at: due_at, failures: failures}
    recovered? = job.kind == :now and failures == 0 and failing?(source)
    source = put_in(source.fetches[job.kind], fetch)

    case {job.kind, result} do
      {:now, {:ok, answer}} ->
        failing = for {harness, {:failing, _}} <- answer.readers, do: harness
        source = %{source | rates: {answer.rates, Enum.sort(failing), now}}
        if recovered?, do: forget_usage(source, now), else: source

      _ ->
        source
    end
  end

  # The numbers from before a failure are old by now.
  defp forget_usage(source, now) do
    fetches =
      Map.new(source.fetches, fn {kind, fetch} ->
        {kind, if(kind == :now, do: fetch, else: new_fetch(now))}
      end)

    %{source | fetches: fetches}
  end

  ## Tests of settings

  defp answer_test(test, result) do
    Process.demonitor(test.monitor, [:flush])
    GenServer.reply(test.from, result)
  end

  defp drop_test(state, monitor) do
    state = %{state | tests: Enum.reject(state.tests, &(&1.monitor == monitor))}

    case Enum.find(state.jobs, fn {_, job} -> job.test && job.test.monitor == monitor end) do
      {pid, _} -> state |> stop_job(pid) |> elem(1)
      nil -> state
    end
  end

  ## Watchers

  defp add_watcher(state, pid, range, now) do
    case state.watchers do
      %{^pid => {^range, _}} ->
        state

      _ ->
        state = remove_watcher(state, pid, now)

        state =
          if watched?(state, range),
            do: retry_failed(state, range, now),
            else: open_range(state, range, now)

        put_in(state.watchers[pid], {range, Process.monitor(pid)})
    end
  end

  defp remove_watcher(state, pid, now) do
    case Map.pop(state.watchers, pid) do
      {nil, _} ->
        state

      {{range, monitor}, watchers} ->
        Process.demonitor(monitor, [:flush])
        state = %{state | watchers: watchers}

        if Enum.any?(watchers, fn {_, {other, _}} -> other == range end),
          do: state,
          else: update_in(state.ranges[range], &%{&1 | unwatched_at: now, changed?: false})
    end
  end

  defp open_range(state, range, now) do
    sources =
      Map.new(state.sources, fn {key, source} ->
        fetch = source.fetches[range] || new_fetch(now)

        fetch =
          case fetch.result do
            {:ok, _} when now - fetch.at >= state.config.max_cache_age_ms -> new_fetch(now)
            _ -> retry_if_failed(fetch, now)
          end

        {key, put_in(source.fetches[range], fetch)}
      end)

    ranges = Map.put(state.ranges, range, %{unwatched_at: nil, sent_at: nil, changed?: false})
    %{state | sources: sources, ranges: ranges}
  end

  defp retry_failed(state, range, now) do
    sources =
      Map.new(state.sources, fn {key, source} ->
        {key, update_in(source.fetches[range], &retry_if_failed(&1, now))}
      end)

    %{state | sources: sources}
  end

  # Somebody has just opened it, so it isn't left waiting after failures.
  defp retry_if_failed(%{result: {:error, _}} = fetch, now), do: %{fetch | due_at: now}
  defp retry_if_failed(fetch, _now), do: fetch

  defp watched?(state, range), do: match?(%{^range => %{unwatched_at: nil}}, state.ranges)

  defp watched(state), do: for({range, %{unwatched_at: nil}} <- state.ranges, do: range)

  defp mark_changed(state, range) do
    if watched?(state, range), do: put_in(state.ranges[range].changed?, true), else: state
  end

  # The first change is sent at once, and those soon after it together.
  defp send_to_watchers(state, now) do
    for {range, %{changed?: true, unwatched_at: nil, sent_at: sent_at}} <- state.ranges,
        is_nil(sent_at) or now - sent_at >= state.config.watcher_ms,
        reduce: state do
      state ->
        message = {:token_usage, range, by_host(state, range, now)}
        for {pid, {^range, _}} <- state.watchers, do: send(pid, message)
        put_in(state.ranges[range], %{unwatched_at: nil, sent_at: now, changed?: false})
    end
  end

  defp drop_unwatched(state, now) do
    dropped =
      for {range, %{unwatched_at: at}} when at != nil <- state.ranges,
          now - at >= state.config.drop_cache_ms,
          do: range

    sources =
      Map.new(state.sources, fn {key, source} ->
        {key, %{source | fetches: Map.drop(source.fetches, dropped)}}
      end)

    %{state | sources: sources, ranges: Map.drop(state.ranges, dropped)}
  end

  ## Views

  defp by_host(state, range, now) do
    Map.new(state.hosts, fn host ->
      source = state.sources[host.source]

      result =
        cond do
          is_nil(source) -> {:error, :token_unreadable}
          failing?(source) -> source.fetches.now.result
          true -> source.fetches[range].result
        end

      {host.id, entry(state, host, result, now)}
    end)
  end

  defp entry(state, host, result, now) do
    {rates, _failing, _until} = rates(state, host, now)
    %{name: host.name, same_as: host.same_as, result: result, rates: rates}
  end

  # With the time from which they are too old.
  defp rates(state, host, now) do
    max_age = state.config.max_rate_age_ms

    case state.sources[host.source] do
      %{rates: {rates, failing, at}} when now - at < max_age -> {rates, failing, at + max_age}
      _ -> {nil, [], nil}
    end
  end

  defp build_snapshot(state, now) do
    hosts =
      for host <- state.hosts do
        source = state.sources[host.source]
        result = if source, do: source.fetches.now.result, else: {:error, :token_unreadable}
        {rates, failing, until} = rates(state, host, now)

        %{
          id: host.id,
          name: host.name,
          state: result,
          rates: rates,
          rates_until: until,
          failing_readers: failing,
          same_as: host.same_as
        }
      end

    snapshot_of(hosts)
  end

  defp snapshot_of(hosts) do
    entries =
      Map.new(
        hosts,
        &{&1.id,
         &1 |> Map.take([:name, :rates, :same_as, :failing_readers]) |> Map.put(:result, &1.state)}
      )

    %{
      configured?: hosts != [],
      rates: Summary.rate(entries),
      expires_at:
        hosts |> Enum.map(& &1.rates_until) |> Enum.reject(&is_nil/1) |> Enum.min(fn -> nil end),
      hosts: hosts
    }
  end

  defp publish(state, now) do
    before = state.snapshot
    state = %{state | snapshot: build_snapshot(state, now)}

    # Watchers get the rates and failures of hosts too.
    state =
      if before && visible(before) == visible(state.snapshot),
        do: state,
        else: Enum.reduce(Map.keys(state.ranges), state, &mark_changed(&2, &1))

    at = if state.published, do: publish_at(state), else: now

    if at && at <= now do
      broadcast(state, {:token_usage_snapshot, state.snapshot})
      %{state | published: state.snapshot, published_at: now}
    else
      state
    end
  end

  # When subscribers need the newest snapshot, or `nil` if theirs is good enough: at once
  # after a visible change, and for the same rates when half of their time is over.
  defp publish_at(%{snapshot: snapshot, published: published, config: config} = state) do
    earliest = state.published_at + config.broadcast_ms

    if visible(snapshot) == visible(published) do
      renewed =
        for {%{rates_until: new}, %{rates_until: old}} when new > old <-
              Enum.zip(snapshot.hosts, published.hosts),
            do: old - div(config.max_rate_age_ms, 2)

      if renewed != [], do: max(Enum.min(renewed), earliest)
    else
      earliest
    end
  end

  # Without the times, which are different after every answer but aren't shown.
  defp visible(snapshot) do
    Enum.map(snapshot.hosts, fn
      %{state: {:ok, now}} = host -> %{host | state: {:ok, %{now | at: 0}}, rates_until: nil}
      host -> %{host | rates_until: nil}
    end)
  end

  defp broadcast(state, message),
    do: Phoenix.PubSub.broadcast(RexWeb.PubSub, state.config.topic, message)
end
