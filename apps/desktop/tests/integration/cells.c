// A synthetic spreadsheet selection, served by GTK on X11 and native Wayland.
// Copy from a focused window so Wayland receives a real input serial.
#include <gtk/gtk.h>

static void provide(GtkClipboard *board, GtkSelectionData *data, guint kind, gpointer state) {
    if (kind == 0) {
        GdkPixbuf *image = gdk_pixbuf_new(GDK_COLORSPACE_RGB, TRUE, 8, 2, 2);
        gdk_pixbuf_fill(image, 0x55aaffff);
        if (!gtk_selection_data_set_pixbuf(data, image))
            g_error("could not serve PNG");
        g_object_unref(image);
    } else {
        const char cells[] = "alpha\tbeta";
        gtk_selection_data_set(data, gtk_selection_data_get_target(data), 8,
                               (const guchar *)cells, sizeof cells - 1);
    }
}

static gboolean copy_cells(GtkWidget *widget, GdkEventKey *key, gpointer state) {
    if (key->keyval != GDK_KEY_c) return FALSE;
    GtkTargetEntry types[] = {
        {"image/png", 0, 0}, {"text/plain;charset=utf-8", 0, 1},
        {"UTF8_STRING", 0, 1}, {"text/plain", 0, 1}
    };
    GtkClipboard *board = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
    if (!gtk_clipboard_set_with_data(board, types, G_N_ELEMENTS(types), provide, NULL, NULL))
        g_error("could not own clipboard");
    return TRUE;
}

int main(int argc, char **argv) {
    gtk_init(&argc, &argv);
    GtkWidget *window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    gtk_window_set_title(GTK_WINDOW(window), "Fixture cells");
    g_signal_connect(window, "key-press-event", G_CALLBACK(copy_cells), NULL);
    gtk_widget_show_all(window);
    gtk_main();
    return 0;
}
