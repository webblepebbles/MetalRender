package com.pebbles_boon.metalrender.api;

import java.util.List;
import java.util.function.BooleanSupplier;
import java.util.function.Consumer;
import java.util.function.Function;
import java.util.function.Supplier;
import net.minecraft.network.chat.Component;

public interface SettingsControls {
    record ListItem(String name, boolean selected, Runnable onSelect) {
    }

    void section(String label);

    void toggle(String label, BooleanSupplier value, Consumer<Boolean> setter);

    void choice(String label, List<String> choices, String value, Consumer<String> setter);

    void info(String label, Supplier<String> value);

    default void info(String label, String value) {
        info(label, () -> value);
    }

    void slider(String label, float min, float max, float step, float value,
            Consumer<Float> setter, Function<Float, Component> formatter);

    default void slider(String label, float min, float max, float step, float value, Consumer<Float> setter) {
        slider(label, min, max, step, value, setter, null);
    }

    void button(String label, Runnable action);

    void list(String label, List<ListItem> items);

    void nested(String title, Consumer<SettingsControls> builder);
}
