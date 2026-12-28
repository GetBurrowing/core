// Build-time modules' hooks (ADR 0055, task 01a0ee08 stage 3). `@extensions`
// is an esbuild alias: core's `platform` profile points it at
// js/extensions/none.js (an empty map), and a with-modules release host points
// it at the entry `mix platform.extensions.assets` generates from its
// configured modules. Core never imports a module's hook by name.
import extensionHooks from "@extensions"
import AppBadge from "./app_badge"
import AttachSheet from "./attach_sheet"
import { AttachFailedPreview } from "../attach_stage"
import ButtonLoading from "./button_loading"
import CalendarScroll from "./calendar_scroll"
import {CalendarAgenda, CalendarDay, CalendarPhoneLayout, CalendarSwipe} from "../lib/load_calendar_mobile"
import CalendarSelection, {CalendarEditorFocus} from "./calendar_selection"
import CandidateClock, { SheetHandleClock } from "./candidate_clock"
import CanvasBack from "./canvas_back"
import CanvasRoomBridge from "./canvas_room_bridge"
import CanvasSidebarResize from "./canvas_sidebar_resize"
import CanvasMobilePanel from "./canvas_mobile_panel"
import ChannelPicker from "./channel_picker"
import ChatDock from "./chat_dock"
import ChatClip from "./chat_clip"
import ChatViewer from "./chat_viewer"
import ChatScrollToMessage from "./chat_scroll_to_message"
import MessageContextPopover from "./message_context_popover"
import CodeBlock from "./code_block"
import CommandPalette from "./command_palette"
import ComposeInput from "./compose_input"
import ComposeSuggestion from "./compose_suggestion"
import ConnectAiCode from "./connect_ai_code"
import CopyToClipboard from "./copy_to_clipboard"
import DateEntryGuard from "./date_entry_guard"
import DoneColumnState from "./done_column_state"
import DragDropUpload from "./drag_drop_upload"
import SearchFocus from "./search_focus"
import EmbedCanvasScale from "./embed_canvas_scale"
import PrototypeFullscreen from "./prototype_fullscreen"
import ExecutionLogScroll from "./execution_log_scroll"
import FilePreviewScale from "./file_preview_scale"
import HexField from "./hex_field"
import InfiniteScroll from "./infinite_scroll"
import InlineEdit from "./inline_edit"
import LargeUpload, { LargeUploadTimeline } from "./large_upload"
import InlineFocus from "./inline_focus"
import InviteSearchEnter from "./invite_search_enter"
import InlineThread from "./inline_thread"
import KanbanDragDrop from "./kanban_drag_drop"
import LazyInlineCanvas from "./lazy_inline_canvas"
import TasksMyListRows from "./tasks_my_list_rows"
import MessageGestures from "./message_gestures"
import MessageActionsCopy from "./message_actions_copy"
import MessageActionsPopover from "./message_actions_popover"
import MarkdownEditor from "./markdown_editor"
import LocalTime from "./local_time"
import MeetingAskFloorVeil from "./meeting_ask_floor_veil"
import MeetingBar from "./meeting_bar"
import {loadIsland} from "../lib/load_island"
import {openLayer} from "../lib/dismissable_overlay"
import MeetingCaptions, { MeetingCaptionsPersist } from "./meeting_captions"
import MeetingClient from "./meeting_client"
import MeetingLobbyPreview from "./meeting_lobby_preview"
import MeetingPresence from "./meeting_presence"
import MeetingPushToTalk from "./meeting_push_to_talk"
import MeetingRoom from "./meeting_room"
import MeetingScreenShare from "./meeting_screen_share"
import MeetingShareButton from "./meeting_share_button"
import MeetingSoundboard from "./meeting_soundboard"
import MeetingSpeakerButton from "./meeting_speaker_button"
import MeetingDevicePanel from "./meeting_device_panel"
import MeetingTimer from "./meeting_timer"
import MeetingTranscript from "./meeting_transcript"
import MeetingVideoTile from "./meeting_video_tile"
import MeetingVoiceWaveform from "./meeting_voice_waveform"
import MeetingCohostFace from "./meeting_cohost_face"
import MeetingWatchdog from "./meeting_watchdog"
import MeetingWhiteboard from "./meeting_whiteboard"
import MermaidDiagram from "./mermaid_diagram"
import MessageEditor from "./message_editor"
import NativeInstallSwitch from "./native_install_switch"
import SwitcherConnected from "./switcher_connected"
import NativeTabBar from "./native_tab_bar"
import PinnedReorder from "./pinned_reorder"
import PushSubscribe from "./push_subscribe"
import ReactionPicker from "./reaction_picker"
import ReactorPopover from "./reactor_popover"
import RouteResume from "./route_resume"
import BrowserRow from "./browser_row"
import BrowserScope from "./browser_scope"
import RowLongPress from "./row_long_press"
import RowContextMenu from "./row_context_menu"
import DetailsPanelState from "./details_panel_state"
import ChatListSettle from "./chat_list_settle"
import ScrollToBottom from "./scroll_to_bottom"
import Sheet from "./sheet"
import ModeToggle from "./mode_toggle"
import SidebarCollapse from "./sidebar_collapse"
import TabPill from "./tab_pill"
import TerminalHost from "./terminal_host"
import TabSwitchCache from "./tab_switch_cache"
import VoiceContext from "./voice_context"
import VoiceTab from "./voice_tab"
import ThemeEditor from "./theme_editor"
import ThemePicker from "./theme_picker"
import ToastPause from "./toast_pause"
// Server flashes clear themselves (task 01a23377); see flash_auto_dismiss.js.
import FlashAutoDismiss from "./flash_auto_dismiss"
// "Open iOS Settings" beside blocked notifications (task 01a23377).
import OpenNativeSettings from "./open_native_settings"
import ViewportBreakpoint from "./viewport_breakpoint"
import FirstRunGoal from "./first_run_goal"
// The one hook a runtime plugin's markup names (ADR 0065): it loads the
// plugin's own script at run time; see plugin_hook.js.
import PluginHook from "./plugin_hook"
// Holds a plugin page's content until its stylesheets apply (task
// 01a25388); see plugin_style_hold.js.
import PluginStyleHold from "./plugin_style_hold"

export default {
  // First, so a core hook of the same name wins over a module's.
  ...extensionHooks,
  AppBadge,
  PluginHook,
  PluginStyleHold,
  AttachFailedPreview,
  AttachSheet,
  ButtonLoading,
  CalendarScroll,
  CalendarAgenda,
  CalendarDay,
  CalendarPhoneLayout,
  CalendarSwipe,
  CalendarSelection,
  CalendarEditorFocus,
  CandidateClock,
  CanvasBack,
  CanvasRoomBridge,
  ChatClip,
  ChatViewer,
  CanvasSidebarResize,
  CanvasMobilePanel,
  ChannelPicker,
  ChatDock,
  ChatScrollToMessage,
  MessageContextPopover,
  CodeBlock,
  CommandPalette,
  ComposeInput,
  ComposeSuggestion,
  ConnectAiCode,
  CopyToClipboard,
  DateEntryGuard,
  DoneColumnState,
  DragDropUpload,
  SearchFocus,
  EmbedCanvasScale,
  PrototypeFullscreen,
  ExecutionLogScroll,
  FilePreviewScale,
  HexField,
  InfiniteScroll,
  InlineEdit,
  LazyInlineCanvas,
  LargeUpload,
  LargeUploadTimeline,
  InlineFocus,
  InviteSearchEnter,
  InlineThread,
  KanbanDragDrop,
  TasksMyListRows,
  LocalTime,
  MessageGestures,
  MessageActionsCopy,
  MessageActionsPopover,
  MarkdownEditor,
  MeetingAskFloorVeil,
  MeetingBar,
  // The phone call view's back (task 01a2ba9f stage 4): js/call_view_layer_island.js.
  CallViewLayer: {mounted() { loadIsland("call_view_layer", "__burrow_call_view_layer").then((a) => a(this, openLayer), () => {}) }},
  MeetingCaptions,
  MeetingCaptionsPersist,
  MeetingClient,
  MeetingLobbyPreview,
  MeetingPresence,
  MeetingPushToTalk,
  MeetingRoom,
  MeetingScreenShare,
  MeetingShareButton,
  MeetingSoundboard,
  MeetingSpeakerButton,
  MeetingDevicePanel,
  MeetingTimer,
  MeetingTranscript,
  MeetingVideoTile,
  MeetingVoiceWaveform,
  MeetingCohostFace,
  MeetingWatchdog,
  MeetingWhiteboard,
  MermaidDiagram,
  MessageEditor,
  NativeInstallSwitch,
  SwitcherConnected,
  NativeTabBar,
  PinnedReorder,
  PushSubscribe,
  ReactionPicker,
  ReactorPopover,
  RouteResume,
  RowLongPress,
  BrowserRow,
  BrowserScope,
  RowContextMenu,
  DetailsPanelState,
  ChatListSettle,
  ScrollToBottom,
  Sheet,
  SheetHandleClock,
  ModeToggle,
  SidebarCollapse,
  TabPill,
  TerminalHost,
  TabSwitchCache,
  VoiceContext,
  VoiceTab,
  ThemeEditor,
  ThemePicker,
  ToastPause,
  FlashAutoDismiss,
  OpenNativeSettings,
  ViewportBreakpoint,
  FirstRunGoal,
}
