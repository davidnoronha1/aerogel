#include "app.pb-c.h"
#include "glib.h"
#include "gst/gstcaps.h"
#include "gst/gstcompat.h"
#include "gst/gstpluginfeature.h"
#include "gst/gstvalue.h"
#include "native.h"
#include <gst/gst.h>
#include <unistd.h>
#include <stdio.h>
#include <string.h>
#include <fcntl.h>

bool gs_init_done = false;

void get_gs_info(GsInfo *output) {
  if (!gs_init_done) {
    gst_init(NULL, NULL);
    gs_init_done = true;
  }
  char *version = gst_version_string();
  output->version = version;
}

void _get_gs_caps_info(GsPadInfo *pad_info, const GstCaps *caps) {
  if (!caps)
    return;

  GArray *caps_array = g_array_sized_new(FALSE, FALSE, sizeof(GsCapability *), gst_caps_get_size(caps));

  for (int i = 0; i < gst_caps_get_size(caps); i++) {
    GstStructure *structure = gst_caps_get_structure(caps, i);
    GstCapsFeatures *features = gst_caps_get_features(caps, i);

	GsCapability *capability = g_new0(GsCapability, 1);
	gs_capability__init(capability);

	capability->name = gst_structure_get_name(structure);
	capability->features = (gchar *)gst_caps_features_to_string(features);

	GArray *fields_array =
		g_array_sized_new(FALSE, FALSE, sizeof(GsCapability__FieldsEntry *),
						  gst_structure_n_fields(structure));

	for (int j = 0; j < gst_structure_n_fields(structure); j++) {
		const gchar *field_name = gst_structure_nth_field_name(structure, j);
		char* field_value = gst_value_serialize(gst_structure_get_value(structure, field_name));

		GsCapability__FieldsEntry *field_entry = g_new0(GsCapability__FieldsEntry, 1);
		gs_capability__fields_entry__init(field_entry);

		field_entry->key = (gchar *)field_name;
		field_entry->value = field_value;

		g_array_append_val(fields_array, field_entry);
	}

	capability->n_fields = fields_array->len;
	capability->fields =
		(GsCapability__FieldsEntry **)g_array_free(fields_array, FALSE);

	g_array_append_val(caps_array, capability);
  }

  pad_info->n_caps = caps_array->len;
  pad_info->caps = (GsCapability **)g_array_free(caps_array, FALSE);
}

void _get_gs_element_pads(GsElementInfo *element_info,
                          GstElementFactory *factory) {
  const GList *pads = gst_element_factory_get_static_pad_templates(factory);
  GArray *input_pads_array = g_array_new(FALSE, FALSE, sizeof(GsPadInfo *));
  GArray *output_pads_array = g_array_new(FALSE, FALSE, sizeof(GsPadInfo *));

  for (const GList *l = pads; l != NULL; l = l->next) {
    const GstStaticPadTemplate *pad_template = (GstStaticPadTemplate *)l->data;

    if (pad_template->name_template == NULL)
      continue;

    GsPadInfo *pad_info = g_new(GsPadInfo, 1);
    gs_pad_info__init(pad_info);

    pad_info->name = pad_template->name_template;

    const GstCaps *caps = gst_static_caps_get(&pad_template->static_caps);
	_get_gs_caps_info(pad_info, caps);

    switch (pad_template->presence) {
    case GST_PAD_ALWAYS:
      pad_info->presence = "always";
      break;
    case GST_PAD_SOMETIMES:
      pad_info->presence = "sometimes";
      break;
    case GST_PAD_REQUEST:
      pad_info->presence = "request";
      break;
    }

    if (pad_template->direction == GST_PAD_SRC) {
      pad_info->direction = "src";
      g_array_append_val(output_pads_array, pad_info);
    } else if (pad_template->direction == GST_PAD_SINK) {
      pad_info->direction = "sink";
      g_array_append_val(input_pads_array, pad_info);
    } else {
      g_free(pad_info);
    }
  }
  element_info->n_input_pads = input_pads_array->len;
  element_info->input_pads =
      (GsPadInfo **)g_array_free(input_pads_array, FALSE);
  element_info->n_output_pads = output_pads_array->len;
  element_info->output_pads =
      (GsPadInfo **)g_array_free(output_pads_array, FALSE);
}

void _get_gs_element_options(GsElementInfo *element_info,
                             GstElementFactory *factory) {
  GObjectClass *klass;
  GParamSpec **pspecs;
  guint n_properties;
  GType type;

  // factory->type is 0 until the plugin is actually loaded; load it first.
  GstPluginFeature *loaded = gst_plugin_feature_load(GST_PLUGIN_FEATURE(factory));
  if (!loaded)
    return;
  GstElementFactory *lf = GST_ELEMENT_FACTORY(loaded);

  type = gst_element_factory_get_element_type(lf);
  if (!type) {
    gst_object_unref(loaded);
    return;
  }

  klass = g_type_class_ref(type);
  if (!klass) {
    gst_object_unref(loaded);
    return;
  }

  pspecs = g_object_class_list_properties(klass, &n_properties);
  if (!pspecs) {
    g_type_class_unref(klass);
    gst_object_unref(loaded);
    return;
  }

  GArray *options_array = g_array_new(FALSE, FALSE, sizeof(GsOptionInfo *));

  for (guint i = 0; i < n_properties; i++) {
    GParamSpec *pspec = pspecs[i];

    if (!(pspec->flags & G_PARAM_READWRITE))
      continue;

    GsOptionInfo *option_info = g_new0(GsOptionInfo, 1);
    gs_option_info__init(option_info);

    option_info->name = (gchar *)g_param_spec_get_name(pspec);
    option_info->nick = (gchar *)g_param_spec_get_nick(pspec);
    option_info->blurb = (gchar *)g_param_spec_get_blurb(pspec);

    GType value_type = G_PARAM_SPEC_VALUE_TYPE(pspec);
    option_info->type_name = (gchar *)g_type_name(value_type);

    const GValue *default_value = g_param_spec_get_default_value(pspec);
    if (default_value) {
      if (G_VALUE_HOLDS_STRING(default_value)) {
        option_info->default_value = (gchar *)g_value_get_string(default_value);
      } else if (G_VALUE_HOLDS_BOOLEAN(default_value)) {
        option_info->default_value =
            g_value_get_boolean(default_value) ? "true" : "false";
      } else if (G_IS_PARAM_SPEC_ENUM(pspec) &&
                 G_VALUE_HOLDS_ENUM(default_value)) {
        GParamSpecEnum *penum = G_PARAM_SPEC_ENUM(pspec);
        gint enum_val = g_value_get_enum(default_value);
        GEnumValue *enum_value = g_enum_get_value(penum->enum_class, enum_val);
        if (enum_value) {
          option_info->default_value = (gchar *)enum_value->value_nick;
        }
      }
    }

    if (G_IS_PARAM_SPEC_INT(pspec)) {
      GParamSpecInt *pint = G_PARAM_SPEC_INT(pspec);
      option_info->int_min = pint->minimum;
      option_info->int_max = pint->maximum;
    } else if (G_IS_PARAM_SPEC_INT64(pspec)) {
      GParamSpecInt64 *pint64 = G_PARAM_SPEC_INT64(pspec);
      option_info->int_min = pint64->minimum;
      option_info->int_max = pint64->maximum;
    } else if (G_IS_PARAM_SPEC_UINT(pspec)) {
      GParamSpecUInt *puint = G_PARAM_SPEC_UINT(pspec);
      option_info->int_min = puint->minimum;
      option_info->int_max = puint->maximum;
    } else if (G_IS_PARAM_SPEC_UINT64(pspec)) {
      GParamSpecUInt64 *puint64 = G_PARAM_SPEC_UINT64(pspec);
      option_info->int_min = puint64->minimum;
      option_info->int_max = puint64->maximum;
    } else if (G_IS_PARAM_SPEC_FLOAT(pspec)) {
      GParamSpecFloat *pfloat = G_PARAM_SPEC_FLOAT(pspec);
      option_info->double_min = pfloat->minimum;
      option_info->double_max = pfloat->maximum;
    } else if (G_IS_PARAM_SPEC_DOUBLE(pspec)) {
      GParamSpecDouble *pdouble = G_PARAM_SPEC_DOUBLE(pspec);
      option_info->double_min = pdouble->minimum;
      option_info->double_max = pdouble->maximum;
    } else if (G_IS_PARAM_SPEC_ENUM(pspec)) {
      GParamSpecEnum *penum = G_PARAM_SPEC_ENUM(pspec);
      GEnumClass *eclass = penum->enum_class;
      if (eclass) {
        GArray *enum_values_array =
            g_array_sized_new(FALSE, FALSE, sizeof(gchar *), eclass->n_values);
        for (guint j = 0; j < eclass->n_values; j++) {
          g_array_append_val(enum_values_array, eclass->values[j].value_nick);
        }
        option_info->n_enum_values = enum_values_array->len;
        option_info->enum_values =
            (gchar **)g_array_free(enum_values_array, FALSE);
      }
    }

    g_array_append_val(options_array, option_info);
  }

  element_info->n_options = options_array->len;
  element_info->options = (GsOptionInfo **)g_array_free(options_array, FALSE);

  g_free(pspecs);
  g_type_class_unref(klass);
  gst_object_unref(loaded);
}

void get_gs_elements(GsElementsInfo *elements_info) {
	if (!gs_init_done) {
	gst_init(NULL, NULL);
	gs_init_done = true;
  }
  GstRegistry *reg = gst_registry_get();
  GList *features =
      gst_registry_get_feature_list(reg, GST_TYPE_ELEMENT_FACTORY);
  GList *orig_features = features;

  GArray *elements_array = g_array_sized_new(
      FALSE, FALSE, sizeof(GsElementInfo *), g_list_length(features));
  features = orig_features;

  while (features != NULL) {
    GstPluginFeature *feature = (GstPluginFeature *)features->data;
    if (GST_IS_ELEMENT_FACTORY(feature)) {
      GstElementFactory *factory = GST_ELEMENT_FACTORY(feature);
      GsElementInfo *element_info = g_new(GsElementInfo, 1);
      gs_element_info__init(element_info);
      element_info->longname =
          (char *)gst_element_factory_get_longname(factory);
      element_info->class_ = (char *)gst_element_factory_get_klass(factory);
      element_info->icon_name =
          (char *)gst_element_factory_get_icon_name(factory);
      element_info->name = (char *)gst_plugin_feature_get_name(feature);
      element_info->description =
          (char *)gst_element_factory_get_description(factory);
      element_info->documentation_uri =
          (char *)gst_element_factory_get_documentation_uri(factory);

      _get_gs_element_pads(element_info, factory);
      _get_gs_element_options(element_info, factory);

      g_array_append_val(elements_array, element_info);
    }
    features = features->next;
  }

  elements_info->n_elements = elements_array->len;
  elements_info->elements =
      (GsElementInfo **)g_array_free(elements_array, FALSE);
  g_list_free(orig_features);
}

// ── Pipeline run / stop ──────────────────────────────────────────────────────

G_LOCK_DEFINE_STATIC(active_loop);
static GMainLoop *g_active_loop = NULL;

// Thread-safe log capture
G_LOCK_DEFINE_STATIC(log_buf);
static GString *g_log_buf = NULL;
#define LOG_MAX (512 * 1024)

static void pipeline_log_fn(GstDebugCategory *cat, GstDebugLevel level,
                             const gchar *file, const gchar *fn,
                             gint line, GObject *obj,
                             GstDebugMessage *msg, gpointer ud) {
  (void)file; (void)fn; (void)line; (void)obj; (void)ud;
  G_LOCK(log_buf);
  if (g_log_buf && g_log_buf->len < LOG_MAX) {
    g_string_append_printf(g_log_buf, "%s %s: %s\n",
                           gst_debug_level_get_name(level),
                           gst_debug_category_get_name(cat),
                           gst_debug_message_get(msg));
  }
  G_UNLOCK(log_buf);
}

typedef struct {
  GstElement *pipeline;
  GMainLoop  *loop;
  gint        exit_code;
  gchar      *error_message;
} RunData;

static gboolean bus_cb(GstBus *bus, GstMessage *msg, gpointer ud) {
  (void)bus;
  RunData *d = (RunData *)ud;
  switch (GST_MESSAGE_TYPE(msg)) {
    case GST_MESSAGE_ERROR: {
      GError *err; gchar *dbg;
      gst_message_parse_error(msg, &err, &dbg);
      d->error_message = g_strdup_printf("%s\n%s", err->message, dbg ? dbg : "");
      G_LOCK(log_buf);
      if (g_log_buf) g_string_append_printf(g_log_buf, "ERROR: %s\n", err->message);
      G_UNLOCK(log_buf);
      g_error_free(err); g_free(dbg);
      d->exit_code = 1;
      g_main_loop_quit(d->loop);
      break;
    }
    case GST_MESSAGE_EOS:
      G_LOCK(log_buf);
      if (g_log_buf) g_string_append(g_log_buf, "EOS\n");
      G_UNLOCK(log_buf);
      d->exit_code = 0;
      g_main_loop_quit(d->loop);
      break;
    case GST_MESSAGE_STATE_CHANGED: {
      if (GST_MESSAGE_SRC(msg) == GST_OBJECT(d->pipeline)) {
        GstState old_s, new_s;
        gst_message_parse_state_changed(msg, &old_s, &new_s, NULL);
        G_LOCK(log_buf);
        if (g_log_buf)
          g_string_append_printf(g_log_buf, "State: %s → %s\n",
                                 gst_element_state_get_name(old_s),
                                 gst_element_state_get_name(new_s));
        G_UNLOCK(log_buf);
      }
      break;
    }
    default: break;
  }
  return TRUE;
}

static gpointer run_thread(gpointer ud) {
  RunData *d = (RunData *)ud;
  GstBus *bus = gst_element_get_bus(d->pipeline);
  gst_bus_add_watch(bus, bus_cb, d);

  GstStateChangeReturn ret = gst_element_set_state(d->pipeline, GST_STATE_PLAYING);
  if (ret == GST_STATE_CHANGE_FAILURE) {
    d->error_message = g_strdup("Failed to set pipeline to PLAYING");
    d->exit_code = 1;
    gst_bus_remove_watch(bus);
    gst_object_unref(bus);
    return NULL;
  }

  g_main_loop_run(d->loop);

  gst_element_set_state(d->pipeline, GST_STATE_NULL);
  GstState state;
  gst_element_get_state(d->pipeline, &state, NULL, 5 * GST_SECOND);
  gst_bus_remove_watch(bus);
  gst_object_unref(bus);
  return NULL;
}

void run_pipeline(GsRunPipelineRequest *request, GsPipelineOutput *output) {
  if (!gs_init_done) { gst_init(NULL, NULL); gs_init_done = true; }
  gs_pipeline_output__init(output);

  if (!request->pipeline || !*request->pipeline) {
    output->exit_code = 1;
    output->error = g_strdup("Pipeline string is empty");
    return;
  }

  g_setenv("GST_DEBUG", "3", TRUE);

  // Set up log capture
  G_LOCK(log_buf);
  if (g_log_buf) g_string_free(g_log_buf, TRUE);
  g_log_buf = g_string_new("");
  G_UNLOCK(log_buf);

  gst_debug_set_active(TRUE);
  gst_debug_add_log_function(pipeline_log_fn, NULL, NULL);

  GError *err = NULL;
  GstElement *pipeline = gst_parse_launch(request->pipeline, &err);
  if (err || !pipeline) {
    output->exit_code = 1;
    output->error = g_strdup(err ? err->message : "Failed to create pipeline");
    if (err) g_error_free(err);
    gst_debug_remove_log_function(pipeline_log_fn);
    return;
  }

  GMainLoop *loop = g_main_loop_new(NULL, FALSE);

  G_LOCK(active_loop);
  g_active_loop = loop;
  G_UNLOCK(active_loop);

  RunData d = { .pipeline = pipeline, .loop = loop, .exit_code = 0, .error_message = NULL };

  GThread *t = g_thread_new("gst-run", run_thread, &d);
  g_thread_join(t);

  G_LOCK(active_loop);
  g_active_loop = NULL;
  G_UNLOCK(active_loop);

  gst_debug_remove_log_function(pipeline_log_fn);
  g_main_loop_unref(loop);
  gst_object_unref(pipeline);

  G_LOCK(log_buf);
  output->output  = g_string_free(g_log_buf, FALSE);
  g_log_buf = NULL;
  G_UNLOCK(log_buf);

  output->exit_code   = d.exit_code;
  output->error       = d.error_message ? d.error_message : g_strdup("");
}

void stop_pipeline(GsInfo *output) {
  G_LOCK(active_loop);
  if (g_active_loop) {
    g_main_loop_quit(g_active_loop);
    output->version = g_strdup("stopping");
  } else {
    output->version = g_strdup("no pipeline running");
  }
  G_UNLOCK(active_loop);
}
