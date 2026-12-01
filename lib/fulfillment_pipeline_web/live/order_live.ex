defmodule FulfillmentPipelineWeb.OrderLive do
  use FulfillmentPipelineWeb, :live_view

  alias FulfillmentPipeline.Fulfillment
  alias FulfillmentPipeline.Order.Server
  alias FulfillmentPipeline.Order.ExceptionAnalyzer

  @filter_keys ~w(search status sort dir page)

  # ---- Page load ----

  # Runs when the page opens. Subscribes to order broadcasts (PubSub) once the
  # WebSocket is connected; that subscription is what feeds handle_info below.
  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(FulfillmentPipeline.PubSub, "orders")
    end

    {:ok,
     assign(socket,
       statuses: Fulfillment.order_statuses(),
       # Orders this tab clicked Analyze on and is still waiting for
       pending_analysis_ids: MapSet.new()
     )}
  end

  # Runs after mount and on every URL change (search, filter, sort, page).
  # The URL holds the filters, so this is where the orders get loaded.
  @impl true
  def handle_params(params, _uri, socket) do
    filters = Map.take(params, @filter_keys)
    page = Fulfillment.list_orders(filters)

    {:noreply,
     assign(socket,
       orders: page.entries,
       page: page,
       filters: filters,
       open_analysis_id: nil,
       filter_form: to_form(Map.take(filters, ~w(search status)))
     )}
  end

  # ---- Messages from other processes (handle_info) ----
  #
  # These come from the server side, not from a click in this browser. Changing
  # the assigns makes LiveView re-render and push the difference to the page.

  # An order's GenServer changed its status: swap in the new copy of that order.
  # Orders not on this page are ignored, and the list is not re-sorted.
  @impl true
  def handle_info({:order_updated, updated_order}, socket) do
    orders =
      Enum.map(socket.assigns.orders, fn order ->
        if order.id == updated_order.id, do: updated_order, else: order
      end)

    {:noreply, assign(socket, orders: orders)}
  end

  # Claude finished analyzing an order: put the analysis on that order. If this
  # tab asked for it, open the modal too, unless one is already open.
  @impl true
  def handle_info({:exception_analyzed, order_id, analysis}, socket) do
    orders =
      Enum.map(socket.assigns.orders, fn order ->
        if order.id == order_id do
          %{order | exception_analysis: analysis}
        else
          order
        end
      end)

    pending_ids = socket.assigns.pending_analysis_ids
    open_id = socket.assigns.open_analysis_id
    should_open = order_id in pending_ids and is_nil(open_id)

    {:noreply,
     assign(socket,
       orders: orders,
       pending_analysis_ids: MapSet.delete(pending_ids, order_id),
       open_analysis_id: if(should_open, do: order_id, else: open_id)
     )}
  end

  # ---- User actions in this browser (handle_event) ----
  #
  # The first argument matches the phx-click / phx-change name in the template.

  # Asks the order's GenServer to move to the next status. Nothing is assigned
  # here; the result comes back as an :order_updated message.
  @impl true
  def handle_event("advance", %{"id" => id}, socket) do
    Server.advance(String.to_integer(id))
    {:noreply, socket}
  end

  # Same round trip as "advance", but puts the order into exception status.
  @impl true
  def handle_event("trigger_exception", %{"id" => id}, socket) do
    Server.trigger_exception(String.to_integer(id))
    {:noreply, socket}
  end

  # Runs the Claude call in a background Task so the page stays responsive.
  # The result comes back as an :exception_analyzed message.
  @impl true
  def handle_event("analyze_exception", %{"id" => id}, socket) do
    order_id = String.to_integer(id)

    # Mark as analyzing in the UI immediately
    orders =
      Enum.map(socket.assigns.orders, fn order ->
        if order.id == order_id do
          %{order | exception_analysis: "Analyzing..."}
        else
          order
        end
      end)

    # Kick off Claude analysis as a supervised Task
    Task.Supervisor.start_child(FulfillmentPipeline.TaskSupervisor, fn ->
      ExceptionAnalyzer.analyze(order_id)
    end)

    {:noreply,
     socket
     |> assign(orders: orders)
     |> update(:pending_analysis_ids, &MapSet.put(&1, order_id))}
  end

  # Opens and closes the analysis modal.
  @impl true
  def handle_event("view_analysis", %{"id" => id}, socket) do
    {:noreply, assign(socket, open_analysis_id: String.to_integer(id))}
  end

  @impl true
  def handle_event("close_analysis", _params, socket) do
    {:noreply, assign(socket, open_analysis_id: nil)}
  end

  # Search box or status dropdown changed: put the new filters in the URL and go
  # back to page 1. The URL change triggers handle_params, which reloads.
  @impl true
  def handle_event("filter", params, socket) do
    filters =
      socket.assigns.filters
      |> Map.merge(Map.take(params, ~w(search status)))
      |> Map.delete("page")

    {:noreply, push_patch(socket, to: pipeline_path(filters))}
  end

  # ---- Rendering and URL helpers ----

  # Clickable column header with an up/down arrow when that column is sorted.
  attr :field, :string, required: true
  attr :label, :string, required: true
  attr :filters, :map, required: true

  defp sort_header(assigns) do
    assigns = assign(assigns, :dir, sort_dir(assigns.filters, assigns.field))

    ~H"""
    <.link
      id={"sort-#{@field}"}
      patch={pipeline_path(next_sort(@filters, @field))}
      class="inline-flex items-center gap-1 hover:text-blue-600"
    >
      {@label}
      <.icon :if={@dir == "asc"} name="hero-arrow-up" class="size-3" />
      <.icon :if={@dir == "desc"} name="hero-arrow-down" class="size-3" />
    </.link>
    """
  end

  # Full-screen overlay; only the analysis text scrolls. Closes with the X, Esc,
  # or a click outside the panel.
  attr :order, :map, required: true

  defp analysis_modal(assigns) do
    ~H"""
    <div
      id="analysis-modal"
      class="fixed inset-0 z-50 flex items-center justify-center bg-black/50 p-4"
      phx-window-keydown="close_analysis"
      phx-key="Escape"
    >
      <div
        role="dialog"
        aria-modal="true"
        aria-labelledby="analysis-modal-title"
        phx-click-away="close_analysis"
        class="w-full max-w-4xl rounded-lg bg-base-100 shadow-xl"
      >
        <.focus_wrap id="analysis-modal-panel" class="flex max-h-[85vh] flex-col">
          <div class="flex items-center justify-between border-b border-base-300 px-6 py-4">
            <h2 id="analysis-modal-title" class="font-semibold text-red-500">
              Exception Analysis — {@order.order_number}
            </h2>
            <button
              id="close-analysis"
              type="button"
              phx-click="close_analysis"
              aria-label="Close"
              class="cursor-pointer rounded p-1 transition-colors hover:bg-base-200"
            >
              <.icon name="hero-x-mark" class="size-5" />
            </button>
          </div>
          <div class="overflow-y-auto overscroll-contain px-6 py-4 text-sm" tabindex="0">
            <span id="analysis-text" class="whitespace-pre-wrap">{@order.exception_analysis}</span>
          </div>
        </.focus_wrap>
      </div>
    </div>
    """
  end

  # The order whose analysis is open, or nil.
  defp open_analysis_order(orders, open_id) do
    Enum.find(orders, &(&1.id == open_id and has_analysis?(&1)))
  end

  defp has_analysis?(order) do
    order.status == "exception" and order.exception_analysis not in [nil, "", "Analyzing..."]
  end

  defp sort_dir(%{"sort" => field, "dir" => dir}, field), do: dir
  defp sort_dir(_filters, _field), do: nil

  # Cycles a column: unsorted -> asc -> desc -> unsorted. Changing sort resets to page 1.
  defp next_sort(filters, field) do
    base = Map.drop(filters, ~w(sort dir page))

    case sort_dir(filters, field) do
      "asc" -> Map.merge(base, %{"sort" => field, "dir" => "desc"})
      "desc" -> base
      _ -> Map.merge(base, %{"sort" => field, "dir" => "asc"})
    end
  end

  defp page_link(filters, page_number), do: pipeline_path(Map.put(filters, "page", page_number))

  # Builds the /pipeline URL, leaving out empty filters.
  defp pipeline_path(filters) do
    query = Map.reject(filters, fn {_key, value} -> value in [nil, ""] end)

    if query == %{}, do: ~p"/pipeline", else: ~p"/pipeline?#{query}"
  end

  # Advance and Exception do nothing for these statuses, so their buttons are hidden.
  defp in_progress?(order), do: order.status not in ~w(delivered exception)

  defp status_color("received"), do: "#888"
  defp status_color("picking"), do: "#f59e0b"
  defp status_color("packing"), do: "#f59e0b"
  defp status_color("shipping"), do: "#3b82f6"
  defp status_color("delivered"), do: "#22c55e"
  defp status_color("exception"), do: "#ef4444"
  defp status_color(_), do: "#888"
end
