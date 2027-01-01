package com.xorvo.ferry.ui

import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color

object FerryColors {
    val Canvas = Color(0xFF080908)
    val Surface = Color(0xFF131612)
    val SurfaceElevated = Color(0xFF1B2019)
    val SurfaceSelected = Color(0xFF202A1B)
    val Hairline = Color(0x16FFFFFF)
    val Lime = Color(0xFFC1FC4C)
    val Ink = Color(0xFFFCFCF9)
    val Sub = Color(0xFFA5A7A3)
    val Amber = Color(0xFFFFB547)
    val Cyan = Color(0xFF5CE0E8)
    val Coral = Color(0xFFFF6B66)
}

private val FerryDarkScheme = darkColorScheme(
    primary = FerryColors.Lime,
    onPrimary = Color.Black,
    secondary = FerryColors.Cyan,
    onSecondary = Color.Black,
    tertiary = FerryColors.Amber,
    background = FerryColors.Canvas,
    onBackground = FerryColors.Ink,
    surface = FerryColors.Surface,
    onSurface = FerryColors.Ink,
    surfaceVariant = FerryColors.SurfaceElevated,
    onSurfaceVariant = FerryColors.Sub,
    outline = FerryColors.Hairline,
    error = FerryColors.Coral,
    onError = Color.Black
)

@Composable
fun FerryTheme(content: @Composable () -> Unit) {
    MaterialTheme(
        colorScheme = FerryDarkScheme,
        content = content
    )
}
