#include "gst/gst.h"
#include <stdio.h>
#define AEROGEL_BEGIN_EXPORT
#define AEROGEL_EXPORTA(a,b,c)
#define AEROGEL_EXPORT(a,b,c,d)
#define AEROGEL_END_EXPORT
#include "exported.h"
#include <glib.h>
#include "src/app.pb-c.h"
#include <string.h>

void _pretty_print_pad(GsPadInfo *pad) {
    g_print("Pad Name: %s\n", pad->name);
    g_print("Presence: %s\n", pad->presence);
    g_print("Direction: %s\n", pad->direction);
    if (pad->caps) {
        for (int i = 0; i < pad->n_caps; i++) {
            GsCapability *cap = pad->caps[i];
            g_print("  Cap %d: %s\n", i + 1, cap->name);
            g_print("    Features: %s\n", cap->features);
            for (size_t j = 0; j < cap->n_fields; j++) {
                GsCapability__FieldsEntry *field = cap->fields[j];
                g_print("    Field: %s = %s\n", field->key, field->value);
            }
        }
    }
}

void _pretty_print_element(GsElementInfo *elem) {
    g_print("Element Name: %s\n", elem->name);
    g_print("Long Name: %s\n", elem->longname);
    g_print("Class: %s\n", elem->class_);
    g_print("Icon Name: %s\n", elem->icon_name);
    g_print("Description: %s\n", elem->description);
    g_print("Documentation URI: %s\n", elem->documentation_uri);

    g_print("Input Pads:\n");
    for (size_t i = 0; i < elem->n_input_pads; i++) {
        GsPadInfo *pad = elem->input_pads[i];
        _pretty_print_pad(pad);
    }

    g_print("Output Pads:\n");
    for (size_t i = 0; i < elem->n_output_pads; i++) {
        GsPadInfo *pad = elem->output_pads[i];
        _pretty_print_pad(pad);
    }

    g_print("Options (Properties):\n");
    for (size_t i = 0; i < elem->n_options; i++) {
        GsOptionInfo *opt = elem->options[i];
        g_print("  - Name: %s, Nick: %s, Type: %s, Default: %s\n",
                opt->name, opt->nick, opt->type_name, opt->default_value ? opt->default_value : "(null)");
    }
}

void main(int argc, char **argv) {
    gst_init(&argc, &argv);
    GsElementsInfo info;
    get_gs_elements(&info);

    for (int i = 0; i < info.n_elements; i++) {
        GsElementInfo *elem = info.elements[i];
        if (strcmp(elem->name, "videoconvert") == 0) {
            _pretty_print_element(elem);
        }
    }
}