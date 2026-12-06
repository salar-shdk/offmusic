#include "mpris.h"

#include <gio/gio.h>
#include <string.h>

// ---------------------------------------------------------------------------
// D-Bus introspection XML — org.mpris.MediaPlayer2 + .Player
// ---------------------------------------------------------------------------
static const char kMprisXml[] =
    "<node>"
    "  <interface name='org.mpris.MediaPlayer2'>"
    "    <property name='CanQuit'              type='b'  access='read'/>"
    "    <property name='CanRaise'             type='b'  access='read'/>"
    "    <property name='HasTrackList'         type='b'  access='read'/>"
    "    <property name='Identity'             type='s'  access='read'/>"
    "    <property name='DesktopEntry'         type='s'  access='read'/>"
    "    <property name='SupportedUriSchemes'  type='as' access='read'/>"
    "    <property name='SupportedMimeTypes'   type='as' access='read'/>"
    "  </interface>"
    "  <interface name='org.mpris.MediaPlayer2.Player'>"
    "    <method name='Next'/>"
    "    <method name='Previous'/>"
    "    <method name='Pause'/>"
    "    <method name='PlayPause'/>"
    "    <method name='Stop'/>"
    "    <method name='Play'/>"
    "    <method name='Seek'>"
    "      <arg type='x' name='Offset' direction='in'/>"
    "    </method>"
    "    <method name='SetPosition'>"
    "      <arg type='o' name='TrackId'  direction='in'/>"
    "      <arg type='x' name='Position' direction='in'/>"
    "    </method>"
    "    <property name='PlaybackStatus' type='s'    access='read'/>"
    "    <property name='Rate'           type='d'    access='readwrite'/>"
    "    <property name='Metadata'       type='a{sv}' access='read'/>"
    "    <property name='Volume'         type='d'    access='readwrite'/>"
    "    <property name='Position'       type='x'    access='read'/>"
    "    <property name='MinimumRate'    type='d'    access='read'/>"
    "    <property name='MaximumRate'    type='d'    access='read'/>"
    "    <property name='CanGoNext'      type='b'    access='read'/>"
    "    <property name='CanGoPrevious'  type='b'    access='read'/>"
    "    <property name='CanPlay'        type='b'    access='read'/>"
    "    <property name='CanPause'       type='b'    access='read'/>"
    "    <property name='CanSeek'        type='b'    access='read'/>"
    "    <property name='CanControl'     type='b'    access='read'/>"
    "    <signal name='Seeked'>"
    "      <arg type='x' name='Position'/>"
    "    </signal>"
    "  </interface>"
    "</node>";

static const char kBusName[]    = "org.mpris.MediaPlayer2.offmusic";
static const char kObjectPath[] = "/org/mpris/MediaPlayer2";

// ---------------------------------------------------------------------------
// State
// ---------------------------------------------------------------------------
typedef struct {
  GDBusConnection* conn;
  guint            bus_name_id;
  guint            obj_root_id;   // org.mpris.MediaPlayer2
  guint            obj_player_id; // org.mpris.MediaPlayer2.Player
  FlMethodChannel* channel;

  // Current track info
  gchar*  title;
  gchar*  artist;
  gchar*  album;
  gchar*  art_url;
  gint64  position_us;   // microseconds
  gint64  duration_us;   // microseconds
  gchar*  status;        // "Playing" | "Paused" | "Stopped"
  gint64  track_number;  // bumped on each metadata change → unique trackid
} MprisState;

// Singleton — there is one MPRIS service per process.
static MprisState* g_state = NULL;

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------
static void send_button(MprisState* s, const char* button) {
  if (!s->channel) return;
  g_autoptr(FlValue) arg = fl_value_new_string(button);
  fl_method_channel_invoke_method(s->channel, "button", arg, NULL, NULL, NULL);
}

// Build the MPRIS Metadata a{sv}.
static GVariant* build_metadata(MprisState* s) {
  GVariantBuilder b;
  g_variant_builder_init(&b, G_VARIANT_TYPE("a{sv}"));

  // mpris:trackid is mandatory; use a fake object path based on a counter.
  gchar trackid[64];
  g_snprintf(trackid, sizeof(trackid),
             "/org/mpris/MediaPlayer2/track/%ld", s->track_number);
  g_variant_builder_add(&b, "{sv}", "mpris:trackid",
                        g_variant_new_object_path(trackid));

  if (s->title && *s->title)
    g_variant_builder_add(&b, "{sv}", "xesam:title",
                          g_variant_new_string(s->title));
  if (s->artist && *s->artist) {
    GVariantBuilder arr;
    g_variant_builder_init(&arr, G_VARIANT_TYPE("as"));
    g_variant_builder_add(&arr, "s", s->artist);
    g_variant_builder_add(&b, "{sv}", "xesam:artist",
                          g_variant_new_variant(g_variant_builder_end(&arr)));
  }
  if (s->album && *s->album)
    g_variant_builder_add(&b, "{sv}", "xesam:album",
                          g_variant_new_string(s->album));
  if (s->art_url && *s->art_url)
    g_variant_builder_add(&b, "{sv}", "mpris:artUrl",
                          g_variant_new_string(s->art_url));
  if (s->duration_us > 0)
    g_variant_builder_add(&b, "{sv}", "mpris:length",
                          g_variant_new_int64(s->duration_us));

  return g_variant_builder_end(&b);
}

// Emit org.freedesktop.DBus.Properties.PropertiesChanged for the Player iface.
static void emit_props_changed(MprisState* s, GVariantBuilder* changed) {
  if (!s->conn) return;
  GVariant* params = g_variant_new("(sa{sv}as)",
                                   "org.mpris.MediaPlayer2.Player",
                                   changed,
                                   NULL);
  g_dbus_connection_emit_signal(s->conn, NULL,
                                kObjectPath,
                                "org.freedesktop.DBus.Properties",
                                "PropertiesChanged",
                                params, NULL);
}

// ---------------------------------------------------------------------------
// D-Bus method call handlers
// ---------------------------------------------------------------------------
static void root_method_call(GDBusConnection* /*conn*/,
                             const gchar* /*sender*/,
                             const gchar* /*obj_path*/,
                             const gchar* /*iface*/,
                             const gchar* method,
                             GVariant* /*params*/,
                             GDBusMethodInvocation* inv,
                             gpointer /*data*/) {
  g_dbus_method_invocation_return_value(inv, NULL);
  (void)method;
}

static void player_method_call(GDBusConnection* /*conn*/,
                               const gchar* /*sender*/,
                               const gchar* /*obj_path*/,
                               const gchar* /*iface*/,
                               const gchar* method,
                               GVariant* /*params*/,
                               GDBusMethodInvocation* inv,
                               gpointer data) {
  MprisState* s = (MprisState*)data;

  if      (strcmp(method, "Play")      == 0) send_button(s, "play");
  else if (strcmp(method, "Pause")     == 0) send_button(s, "pause");
  else if (strcmp(method, "PlayPause") == 0) {
    // Toggle: send play if not playing, pause if playing.
    gboolean playing = s->status && strcmp(s->status, "Playing") == 0;
    send_button(s, playing ? "pause" : "play");
  }
  else if (strcmp(method, "Stop")      == 0) send_button(s, "stop");
  else if (strcmp(method, "Next")      == 0) send_button(s, "next");
  else if (strcmp(method, "Previous")  == 0) send_button(s, "previous");
  // Seek / SetPosition: not routed to Flutter in this version.

  g_dbus_method_invocation_return_value(inv, NULL);
}

// ---------------------------------------------------------------------------
// D-Bus property getters
// ---------------------------------------------------------------------------
static GVariant* root_get_property(GDBusConnection* /*conn*/,
                                   const gchar* /*sender*/,
                                   const gchar* /*obj_path*/,
                                   const gchar* /*iface*/,
                                   const gchar* prop,
                                   GError** /*error*/,
                                   gpointer /*data*/) {
  if (strcmp(prop, "CanQuit")     == 0) return g_variant_new_boolean(TRUE);
  if (strcmp(prop, "CanRaise")    == 0) return g_variant_new_boolean(FALSE);
  if (strcmp(prop, "HasTrackList")== 0) return g_variant_new_boolean(FALSE);
  if (strcmp(prop, "Identity")    == 0) return g_variant_new_string("offmusic");
  if (strcmp(prop, "DesktopEntry")== 0) return g_variant_new_string("offmusic");
  if (strcmp(prop, "SupportedUriSchemes") == 0)
    return g_variant_new_strv(NULL, 0);
  if (strcmp(prop, "SupportedMimeTypes") == 0)
    return g_variant_new_strv(NULL, 0);
  return NULL;
}

static GVariant* player_get_property(GDBusConnection* /*conn*/,
                                     const gchar* /*sender*/,
                                     const gchar* /*obj_path*/,
                                     const gchar* /*iface*/,
                                     const gchar* prop,
                                     GError** /*error*/,
                                     gpointer data) {
  MprisState* s = (MprisState*)data;

  if (strcmp(prop, "PlaybackStatus") == 0)
    return g_variant_new_string(s->status ? s->status : "Stopped");
  if (strcmp(prop, "Rate")           == 0) return g_variant_new_double(1.0);
  if (strcmp(prop, "MinimumRate")    == 0) return g_variant_new_double(1.0);
  if (strcmp(prop, "MaximumRate")    == 0) return g_variant_new_double(1.0);
  if (strcmp(prop, "Volume")         == 0) return g_variant_new_double(1.0);
  if (strcmp(prop, "Position")       == 0) return g_variant_new_int64(s->position_us);
  if (strcmp(prop, "CanGoNext")      == 0) return g_variant_new_boolean(TRUE);
  if (strcmp(prop, "CanGoPrevious")  == 0) return g_variant_new_boolean(TRUE);
  if (strcmp(prop, "CanPlay")        == 0) return g_variant_new_boolean(TRUE);
  if (strcmp(prop, "CanPause")       == 0) return g_variant_new_boolean(TRUE);
  if (strcmp(prop, "CanSeek")        == 0) return g_variant_new_boolean(TRUE);
  if (strcmp(prop, "CanControl")     == 0) return g_variant_new_boolean(TRUE);
  if (strcmp(prop, "Metadata")       == 0) return build_metadata(s);
  return NULL;
}

static gboolean player_set_property(GDBusConnection* /*conn*/,
                                    const gchar* /*sender*/,
                                    const gchar* /*obj_path*/,
                                    const gchar* /*iface*/,
                                    const gchar* /*prop*/,
                                    GVariant* /*val*/,
                                    GError** /*error*/,
                                    gpointer /*data*/) {
  return TRUE; // Rate / Volume writes are silently accepted.
}

static const GDBusInterfaceVTable kRootVTable = {
    root_method_call, root_get_property, NULL, {0}};
static const GDBusInterfaceVTable kPlayerVTable = {
    player_method_call, player_get_property, player_set_property, {0}};

// ---------------------------------------------------------------------------
// Bus-acquired callback: register both MPRIS interfaces
// ---------------------------------------------------------------------------
static void on_bus_acquired(GDBusConnection* conn,
                            const gchar* /*name*/,
                            gpointer data) {
  MprisState* s = (MprisState*)data;
  s->conn = conn;

  g_autoptr(GError) err = NULL;
  g_autoptr(GDBusNodeInfo) node =
      g_dbus_node_info_new_for_xml(kMprisXml, &err);
  if (!node) {
    g_warning("MPRIS: failed to parse introspection XML: %s",
              err ? err->message : "?");
    return;
  }

  s->obj_root_id = g_dbus_connection_register_object(
      conn, kObjectPath,
      g_dbus_node_info_lookup_interface(node, "org.mpris.MediaPlayer2"),
      &kRootVTable, s, NULL, &err);
  if (!s->obj_root_id)
    g_warning("MPRIS: register root failed: %s", err ? err->message : "?");

  s->obj_player_id = g_dbus_connection_register_object(
      conn, kObjectPath,
      g_dbus_node_info_lookup_interface(node, "org.mpris.MediaPlayer2.Player"),
      &kPlayerVTable, s, NULL, &err);
  if (!s->obj_player_id)
    g_warning("MPRIS: register player failed: %s", err ? err->message : "?");
}

// ---------------------------------------------------------------------------
// Flutter MethodChannel handler  (Flutter → native)
// ---------------------------------------------------------------------------
static void on_method_call(FlMethodChannel* /*channel*/,
                           FlMethodCall* call,
                           gpointer data) {
  MprisState* s = (MprisState*)data;
  const gchar* method = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);

  if (strcmp(method, "setMetadata") == 0 &&
      fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
    g_free(s->title);
    g_free(s->artist);
    g_free(s->album);
    g_free(s->art_url);

    FlValue* v;
    v = fl_value_lookup_string(args, "title");
    s->title  = g_strdup(v && fl_value_get_type(v) == FL_VALUE_TYPE_STRING
                             ? fl_value_get_string(v) : "");
    v = fl_value_lookup_string(args, "artist");
    s->artist = g_strdup(v && fl_value_get_type(v) == FL_VALUE_TYPE_STRING
                             ? fl_value_get_string(v) : "");
    v = fl_value_lookup_string(args, "album");
    s->album  = g_strdup(v && fl_value_get_type(v) == FL_VALUE_TYPE_STRING
                             ? fl_value_get_string(v) : "");
    v = fl_value_lookup_string(args, "thumbnail");
    s->art_url = g_strdup(v && fl_value_get_type(v) == FL_VALUE_TYPE_STRING
                              ? fl_value_get_string(v) : "");
    s->track_number++;

    if (s->conn) {
      GVariantBuilder changed;
      g_variant_builder_init(&changed, G_VARIANT_TYPE("a{sv}"));
      g_variant_builder_add(&changed, "{sv}", "Metadata", build_metadata(s));
      emit_props_changed(s, &changed);
    }

  } else if (strcmp(method, "setState") == 0 &&
             fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
    FlValue* v;
    v = fl_value_lookup_string(args, "state");
    const char* raw = (v && fl_value_get_type(v) == FL_VALUE_TYPE_STRING)
                          ? fl_value_get_string(v) : "stopped";
    g_free(s->status);
    if      (strcmp(raw, "playing") == 0) s->status = g_strdup("Playing");
    else if (strcmp(raw, "paused")  == 0) s->status = g_strdup("Paused");
    else                                  s->status = g_strdup("Stopped");

    v = fl_value_lookup_string(args, "positionMs");
    if (v && (fl_value_get_type(v) == FL_VALUE_TYPE_INT))
      s->position_us = (gint64)fl_value_get_int(v) * 1000;

    v = fl_value_lookup_string(args, "durationMs");
    if (v && (fl_value_get_type(v) == FL_VALUE_TYPE_INT))
      s->duration_us = (gint64)fl_value_get_int(v) * 1000;

    if (s->conn) {
      GVariantBuilder changed;
      g_variant_builder_init(&changed, G_VARIANT_TYPE("a{sv}"));
      g_variant_builder_add(&changed, "{sv}", "PlaybackStatus",
                            g_variant_new_string(s->status));
      g_variant_builder_add(&changed, "{sv}", "Metadata", build_metadata(s));
      emit_props_changed(s, &changed);
    }
  }

  fl_method_call_respond_success(call, NULL, NULL);
}

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------
gboolean mpris_init(FlBinaryMessenger* messenger) {
  g_assert(g_state == NULL); // call once

  MprisState* s = g_new0(MprisState, 1);
  s->status       = g_strdup("Stopped");
  s->title        = g_strdup("");
  s->artist       = g_strdup("");
  s->album        = g_strdup("");
  s->art_url      = g_strdup("");
  g_state = s;

  // Register the Flutter MethodChannel so Dart can push metadata/state.
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  s->channel = fl_method_channel_new(
      messenger, "offmusic/media_controls",
      FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      s->channel, on_method_call, s, NULL);

  // Acquire the MPRIS bus name on the session bus (async; callbacks fire on
  // the GLib main loop which Flutter's Linux embedder already runs).
  s->bus_name_id = g_bus_own_name(
      G_BUS_TYPE_SESSION,
      kBusName,
      G_BUS_NAME_OWNER_FLAGS_NONE,
      on_bus_acquired,
      NULL,  // name_acquired_handler
      NULL,  // name_lost_handler
      s, NULL);

  return s->bus_name_id != 0;
}
