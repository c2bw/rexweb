defmodule RexWebWeb.Icons do
  @moduledoc """
  Inline stroke SVG icons for RexWeb workspace chrome.

  Self-hosted with zero external asset or CDN dependencies.
  """

  use Phoenix.Component

  attr :name, :atom, required: true
  attr :class, :string, default: "size-3.5"

  def ui_icon(%{name: :grip} = assigns) do
    ~H"""
    <svg class={@class} viewBox="0 0 16 16" fill="currentColor" aria-hidden="true">
      <circle cx="6" cy="4" r="1" />
      <circle cx="10" cy="4" r="1" />
      <circle cx="6" cy="8" r="1" />
      <circle cx="10" cy="8" r="1" />
      <circle cx="6" cy="12" r="1" />
      <circle cx="10" cy="12" r="1" />
    </svg>
    """
  end

  def ui_icon(%{name: :menu} = assigns) do
    ~H"""
    <svg
      class={@class}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      stroke-width="1.6"
      stroke-linecap="round"
      aria-hidden="true"
    >
      <path d="M2.5 4h11M2.5 8h11M2.5 12h11" />
    </svg>
    """
  end

  def ui_icon(%{name: :sidebar} = assigns) do
    ~H"""
    <svg
      class={@class}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      stroke-width="1.5"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <rect x="2" y="2.5" width="12" height="11" rx="1.75" />
      <path d="M6 2.5v11" />
    </svg>
    """
  end

  def ui_icon(%{name: :search} = assigns) do
    ~H"""
    <svg
      class={@class}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      stroke-width="1.6"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <circle cx="7" cy="7" r="4.5" />
      <path d="M10.5 10.5 13.5 13.5" />
    </svg>
    """
  end

  def ui_icon(%{name: :zoom} = assigns) do
    ~H"""
    <svg
      class={@class}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      stroke-width="1.5"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <path d="M9.5 2.5h4v4M6.5 13.5h-4v-4M13.5 2.5 9.25 6.75M2.5 13.5l4.25-4.25" />
    </svg>
    """
  end

  def ui_icon(%{name: :split_h} = assigns) do
    ~H"""
    <svg
      class={@class}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      stroke-width="1.5"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <rect x="2" y="2.5" width="12" height="11" rx="1.5" />
      <path d="M8 2.5v11" />
    </svg>
    """
  end

  def ui_icon(%{name: :split_v} = assigns) do
    ~H"""
    <svg
      class={@class}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      stroke-width="1.5"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <rect x="2" y="2.5" width="12" height="11" rx="1.5" />
      <path d="M2 8h12" />
    </svg>
    """
  end

  def ui_icon(%{name: :refresh} = assigns) do
    ~H"""
    <svg
      class={@class}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      stroke-width="1.5"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <path d="M13 8a5 5 0 1 1-1.35-3.42" />
      <path d="M13 2.5v2.75h-2.75" />
    </svg>
    """
  end

  def ui_icon(%{name: :close} = assigns) do
    ~H"""
    <svg
      class={@class}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      stroke-width="1.6"
      stroke-linecap="round"
      aria-hidden="true"
    >
      <path d="M4 4l8 8M12 4l-8 8" />
    </svg>
    """
  end

  def ui_icon(%{name: :edit} = assigns) do
    ~H"""
    <svg
      class={@class}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      stroke-width="1.5"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <path d="M11.2 2.8a1.4 1.4 0 0 1 2 2L6 12l-3 .75.75-3 7.45-6.95Z" />
    </svg>
    """
  end

  def ui_icon(%{name: :plus} = assigns) do
    ~H"""
    <svg
      class={@class}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      stroke-width="1.75"
      stroke-linecap="round"
      aria-hidden="true"
    >
      <path d="M8 3.25v9.5M3.25 8h9.5" />
    </svg>
    """
  end

  def ui_icon(%{name: :server} = assigns) do
    ~H"""
    <svg
      class={@class}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      stroke-width="1.5"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <rect x="2.25" y="2.5" width="11.5" height="4.5" rx="1.25" />
      <rect x="2.25" y="9" width="11.5" height="4.5" rx="1.25" />
      <circle cx="4.75" cy="4.75" r="0.6" fill="currentColor" stroke="none" />
      <circle cx="4.75" cy="11.25" r="0.6" fill="currentColor" stroke="none" />
    </svg>
    """
  end

  def ui_icon(%{name: :forwards} = assigns) do
    ~H"""
    <svg
      class={@class}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      stroke-width="1.5"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <path d="M2.5 5.5h9.5M9.5 3l2.5 2.5L9.5 8M13.5 10.5H4M6.5 8 4 10.5 6.5 13" />
    </svg>
    """
  end

  def ui_icon(%{name: :theme} = assigns) do
    ~H"""
    <svg
      class={@class}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      stroke-width="1.5"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <circle cx="8" cy="8" r="5.5" />
      <path d="M8 2.5v11" />
      <path d="M8 2.5a5.5 5.5 0 0 1 0 11" fill="currentColor" fill-opacity="0.25" />
    </svg>
    """
  end

  def ui_icon(%{name: :command} = assigns) do
    ~H"""
    <svg
      class={@class}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      stroke-width="1.5"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <path d="M5.5 5.5V4a1.5 1.5 0 1 0-1.5 1.5h1.5Zm0 5V12a1.5 1.5 0 1 1-1.5-1.5h1.5Zm5-5V4A1.5 1.5 0 1 1 12 5.5h-1.5Zm0 5V12a1.5 1.5 0 1 0 1.5-1.5h-1.5Zm-5-5h5v5h-5v-5Z" />
    </svg>
    """
  end

  def ui_icon(%{name: :zen} = assigns) do
    ~H"""
    <svg
      class={@class}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      stroke-width="1.5"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <path d="M2.5 6V2.5H6M10 2.5h3.5V6M13.5 10v3.5H10M6 13.5H2.5V10" />
    </svg>
    """
  end

  def ui_icon(%{name: :zen_exit} = assigns) do
    ~H"""
    <svg
      class={@class}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      stroke-width="1.5"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <path d="M6 2.5V6H2.5M10 2.5V6h3.5M10 13.5V10h3.5M6 13.5V10H2.5" />
    </svg>
    """
  end

  def ui_icon(%{name: :logout} = assigns) do
    ~H"""
    <svg
      class={@class}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      stroke-width="1.5"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <path d="M6 2.5H3.75A1.25 1.25 0 0 0 2.5 3.75v8.5A1.25 1.25 0 0 0 3.75 13.5H6" />
      <path d="M10.5 5.25 13.5 8l-3 2.75M13.5 8H6.5" />
    </svg>
    """
  end

  def ui_icon(%{name: :chevron_down} = assigns) do
    ~H"""
    <svg
      class={@class}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      stroke-width="1.6"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <path d="M4.5 6.25 8 9.75l3.5-3.5" />
    </svg>
    """
  end

  def ui_icon(%{name: :arrow_up} = assigns) do
    ~H"""
    <svg
      class={@class}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      stroke-width="1.6"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <path d="M8 12.5v-9M4.5 7 8 3.5 11.5 7" />
    </svg>
    """
  end

  def ui_icon(%{name: :minimize} = assigns) do
    ~H"""
    <svg
      class={@class}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      stroke-width="1.6"
      stroke-linecap="round"
      aria-hidden="true"
    >
      <path d="M3.5 11.5h9" />
    </svg>
    """
  end

  def ui_icon(%{name: :script} = assigns) do
    ~H"""
    <svg
      class={@class}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      stroke-width="1.5"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <rect x="2.25" y="2.75" width="11.5" height="10.5" rx="2" />
      <path d="M5 6.25 7.25 8 5 9.75" />
      <path d="M8.75 10h2.5" />
    </svg>
    """
  end

  def ui_icon(%{name: :working_spinner} = assigns) do
    ~H"""
    <svg class={@class} viewBox="0 0 16 16" fill="currentColor" aria-hidden="true">
      <circle cx="8" cy="2.6" r="1.55" />
      <circle cx="3.32" cy="5.3" r="1.55" opacity="0.8" />
      <circle cx="3.32" cy="10.7" r="1.55" opacity="0.6" />
      <circle cx="8" cy="13.4" r="1.55" opacity="0.4" />
      <circle cx="12.68" cy="10.7" r="1.55" opacity="0.24" />
      <circle cx="12.68" cy="5.3" r="1.55" opacity="0.12" />
    </svg>
    """
  end

  def ui_icon(%{name: :sound} = assigns) do
    ~H"""
    <svg
      class={@class}
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      stroke-width="1.5"
      stroke-linecap="round"
      stroke-linejoin="round"
      aria-hidden="true"
    >
      <path d="M2.75 6.25h2.4l3.1-2.5v8.5l-3.1-2.5h-2.4a.75.75 0 0 1-.75-.75V7a.75.75 0 0 1 .75-.75Z" />
      <path d="M10.75 5.75a3.25 3.25 0 0 1 0 4.5" />
      <path d="M12.6 4.1a5.5 5.5 0 0 1 0 7.8" />
    </svg>
    """
  end
end
