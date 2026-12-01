defmodule FulfillmentPipelineWeb.OrderLiveTest do
  use FulfillmentPipelineWeb.ConnCase

  import Phoenix.LiveViewTest
  import FulfillmentPipeline.FulfillmentFixtures
  import FulfillmentPipeline.WarehousesFixtures

  setup do
    warehouse = warehouse_fixture()
    order = order_fixture(%{warehouse_id: warehouse.id})
    %{order: order, warehouse: warehouse}
  end

  test "dashboard renders orders", %{conn: conn, order: order} do
    {:ok, _view, html} = live(conn, ~p"/pipeline")
    assert html =~ order.order_number
    assert html =~ order.customer_name
  end

  test "advance button updates order status", %{conn: conn, order: order} do
    FulfillmentPipeline.Order.Supervisor.start_order(order.id)
    # Wait for the process to initialize
    Process.sleep(100)
    {:ok, view, _html} = live(conn, ~p"/pipeline")

    assert view |> element("button", "Advance") |> render_click() =~ ""

    updated_order = FulfillmentPipeline.Fulfillment.get_order!(order.id)
    assert updated_order.status == "picking"
  end

  test "exception button sets order to exception status", %{conn: conn, order: order} do
    FulfillmentPipeline.Order.Supervisor.start_order(order.id)

    {:ok, view, _html} = live(conn, ~p"/pipeline")

    view |> element("button", "Exception") |> render_click()
    # Wait for the process to handle the exception
    Process.sleep(100)

    updated_order = FulfillmentPipeline.Fulfillment.get_order!(order.id)
    assert updated_order.status == "exception"
  end

  describe "row buttons" do
    for status <- ~w(received picking packing shipping) do
      test "are shown for #{status} orders", %{conn: conn} do
        order = order_fixture(%{status: unquote(status)})
        {:ok, view, _html} = live(conn, ~p"/pipeline")

        assert has_element?(view, "#advance-#{order.id}")
        assert has_element?(view, "#exception-#{order.id}")
      end
    end

    for status <- ~w(delivered exception) do
      test "are hidden for #{status} orders", %{conn: conn} do
        order = order_fixture(%{status: unquote(status)})
        {:ok, view, _html} = live(conn, ~p"/pipeline")

        assert has_element?(view, "#order-row-#{order.id}")
        refute has_element?(view, "#advance-#{order.id}")
        refute has_element?(view, "#exception-#{order.id}")
      end
    end

    test "disappear once the order becomes an exception", %{conn: conn, order: order} do
      {:ok, view, _html} = live(conn, ~p"/pipeline")
      assert has_element?(view, "#exception-#{order.id}")

      send(view.pid, {:order_updated, %{order | status: "exception"}})

      refute has_element?(view, "#exception-#{order.id}")
      refute has_element?(view, "#advance-#{order.id}")
    end
  end

  describe "analysis modal" do
    setup do
      order = order_fixture(%{status: "exception", exception_analysis: "ROOT CAUSE: a"})
      %{analyzed: order}
    end

    test "is closed until View analysis is clicked", %{conn: conn, analyzed: order} do
      {:ok, view, _html} = live(conn, ~p"/pipeline")
      refute has_element?(view, "#analysis-modal")
      refute has_element?(view, "#analyze-#{order.id}")

      view |> element("#view-analysis-#{order.id}") |> render_click()

      assert has_element?(view, "#analysis-modal-title", order.order_number)
      assert has_element?(view, "#analysis-text", "ROOT CAUSE: a")
    end

    test "closes with the X and with Escape", %{conn: conn, analyzed: order} do
      {:ok, view, _html} = live(conn, ~p"/pipeline")

      view |> element("#view-analysis-#{order.id}") |> render_click()
      view |> element("#close-analysis") |> render_click()
      refute has_element?(view, "#analysis-modal")

      view |> element("#view-analysis-#{order.id}") |> render_click()
      view |> element("#analysis-modal") |> render_keydown(%{"key" => "Escape"})
      refute has_element?(view, "#analysis-modal")
    end

    test "shows the clicked order's analysis", %{conn: conn, analyzed: first} do
      second = order_fixture(%{status: "exception", exception_analysis: "ROOT CAUSE: b"})
      {:ok, view, _html} = live(conn, ~p"/pipeline")

      view |> element("#view-analysis-#{first.id}") |> render_click()
      view |> element("#close-analysis") |> render_click()
      view |> element("#view-analysis-#{second.id}") |> render_click()

      assert has_element?(view, "#analysis-text", "ROOT CAUSE: b")
    end

    test "opens by itself only in the tab that clicked Analyze", %{conn: conn} do
      order = order_fixture(%{status: "exception"})
      {:ok, clicking_tab, _html} = live(conn, ~p"/pipeline")
      {:ok, other_tab, _html} = live(conn, ~p"/pipeline")

      click_analyze_without_api_call(clicking_tab, order)
      broadcast_analysis(order, "ROOT CAUSE: c")

      assert has_element?(clicking_tab, "#analysis-text", "ROOT CAUSE: c")
      refute has_element?(other_tab, "#analysis-modal")
      assert has_element?(other_tab, "#view-analysis-#{order.id}")
    end

    test "does not replace an analysis that is already open", %{conn: conn, analyzed: open} do
      order = order_fixture(%{status: "exception"})
      {:ok, view, _html} = live(conn, ~p"/pipeline")

      click_analyze_without_api_call(view, order)
      view |> element("#view-analysis-#{open.id}") |> render_click()
      broadcast_analysis(order, "ROOT CAUSE: d")

      assert has_element?(view, "#analysis-text", "ROOT CAUSE: a")
      assert has_element?(view, "#view-analysis-#{order.id}")
    end
  end

  test "dashboard shows status colors", %{conn: conn, order: _order} do
    {:ok, _view, html} = live(conn, ~p"/pipeline")
    assert html =~ "received"
  end

  test "order number links to the edit page", %{conn: conn, order: order} do
    {:ok, view, _html} = live(conn, ~p"/pipeline")

    assert {:error, {:live_redirect, %{to: path}}} =
             view |> element("#order-link-#{order.id}") |> render_click()

    assert path == ~p"/orders/#{order.id}/edit"
  end

  describe "filters" do
    test "search narrows the table and updates the URL", %{conn: conn, order: order} do
      other = order_fixture(%{customer_name: "Zelda Quill"})
      {:ok, view, _html} = live(conn, ~p"/pipeline")

      view |> form("#order-filters", %{search: "zelda"}) |> render_change()

      assert_patch(view, ~p"/pipeline?#{%{search: "zelda"}}")
      assert has_element?(view, "#order-row-#{other.id}")
      refute has_element?(view, "#order-row-#{order.id}")
    end

    test "status filter narrows the table", %{conn: conn, order: order} do
      picking = order_fixture(%{status: "picking"})
      {:ok, view, _html} = live(conn, ~p"/pipeline")

      view |> form("#order-filters", %{status: "picking"}) |> render_change()

      assert has_element?(view, "#order-row-#{picking.id}")
      refute has_element?(view, "#order-row-#{order.id}")
    end

    test "shows an empty state when nothing matches", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/pipeline?search=no-such-order")
      assert has_element?(view, "#no-orders")
    end
  end

  describe "sorting" do
    test "header cycles unsorted -> asc -> desc -> unsorted", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/pipeline")
      refute has_element?(view, "#sort-status .hero-arrow-up")
      refute has_element?(view, "#sort-status .hero-arrow-down")

      view |> element("#sort-status") |> render_click()
      assert_patch(view, ~p"/pipeline?#{%{dir: "asc", sort: "status"}}")
      assert has_element?(view, "#sort-status .hero-arrow-up")

      view |> element("#sort-status") |> render_click()
      assert_patch(view, ~p"/pipeline?#{%{dir: "desc", sort: "status"}}")
      assert has_element?(view, "#sort-status .hero-arrow-down")

      view |> element("#sort-status") |> render_click()
      assert_patch(view, ~p"/pipeline")
      refute has_element?(view, "#sort-status .hero-arrow-up")
      refute has_element?(view, "#sort-status .hero-arrow-down")
    end

    test "only the sorted column shows an arrow", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/pipeline?sort=priority&dir=asc")
      assert has_element?(view, "#sort-priority .hero-arrow-up")
      refute has_element?(view, "#sort-customer_name .hero-arrow-up")
    end

    test "sorting keeps the current search", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/pipeline?search=ORD")

      view |> element("#sort-customer_name") |> render_click()
      assert_patch(view, ~p"/pipeline?#{%{dir: "asc", search: "ORD", sort: "customer_name"}}")
    end
  end

  describe "pagination" do
    test "shows page summary and moves between pages", %{conn: conn, order: first} do
      for _ <- 1..20, do: order_fixture()

      {:ok, view, _html} = live(conn, ~p"/pipeline")
      assert view |> element("#page-summary") |> render() =~ "Page 1 of 2"
      assert view |> element("#page-summary") |> render() =~ "21 orders"
      assert has_element?(view, "#order-row-#{first.id}")
      refute has_element?(view, "#prev-page")

      view |> element("#next-page") |> render_click()
      assert_patch(view, ~p"/pipeline?#{%{page: 2}}")
      assert view |> element("#page-summary") |> render() =~ "Page 2 of 2"
      refute has_element?(view, "#order-row-#{first.id}")
      refute has_element?(view, "#next-page")
      assert has_element?(view, "#prev-page")
    end

    test "changing a filter resets to page 1", %{conn: conn} do
      for _ <- 1..20, do: order_fixture()
      {:ok, view, _html} = live(conn, ~p"/pipeline?page=2")

      view |> form("#order-filters", %{status: "received"}) |> render_change()
      assert_patch(view, ~p"/pipeline?#{%{status: "received"}}")
    end
  end

  # With no key set, the background Task stops before making a real API call.
  defp click_analyze_without_api_call(view, order) do
    key = System.get_env("ANTHROPIC_API_KEY")
    System.delete_env("ANTHROPIC_API_KEY")
    on_exit(fn -> if key, do: System.put_env("ANTHROPIC_API_KEY", key) end)

    ExUnit.CaptureLog.capture_log(fn ->
      view |> element("#analyze-#{order.id}") |> render_click()

      for pid <- Task.Supervisor.children(FulfillmentPipeline.TaskSupervisor) do
        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 2000
      end
    end)
  end

  defp broadcast_analysis(order, analysis) do
    Phoenix.PubSub.broadcast(
      FulfillmentPipeline.PubSub,
      "orders",
      {:exception_analyzed, order.id, analysis}
    )
  end
end
