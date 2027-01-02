package com.archiveprocessor.capture.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.FilterChip
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp

private val MONTHS = listOf("Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec")

/** Minimal on-phone tagging shown when a document segment is finished: quality + date. Subjects are
 *  intentionally NOT here — the Mac handles those. [onApply] ends the segment (Skip passes nulls) and
 *  sends it to the Mac to tag; [onCancel] closes without ending it (End segment was a mistake — keep
 *  shooting the same document). Gesture-dismiss is disabled by the caller, so one of these is always chosen. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
fun SegmentTagSheet(
    recentYears: List<Int>,
    onApply: (quality: String?, year: Int?, month: Int?) -> Unit,
    onCancel: () -> Unit
) {
    var quality by rememberSaveable { mutableStateOf<Int?>(null) }
    var selectedYear by rememberSaveable { mutableStateOf<Int?>(null) }
    var month by rememberSaveable { mutableStateOf<Int?>(null) }
    var customYear by rememberSaveable { mutableStateOf("") }

    val availableYears = recentYears.filter { it in 100..9999 }
    val year = if (customYear.isEmpty()) {
        selectedYear
    } else {
        customYear.takeIf { it.length in 3..4 }
            ?.toIntOrNull()?.takeIf { it in 100..9999 }
    }
    val invalidYear = customYear.isNotEmpty() && year == null

    Column(
        Modifier.fillMaxWidth().padding(20.dp).verticalScroll(rememberScrollState()),
        verticalArrangement = Arrangement.spacedBy(14.dp)
    ) {
        Text("Tag this document", style = MaterialTheme.typography.titleLarge)

        Text("Quality", style = MaterialTheme.typography.labelLarge)
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            (0..3).forEach { q ->
                FilterChip(
                    selected = quality == q,
                    onClick = { quality = if (quality == q) null else q },
                    label = { Text(if (q == 0) "0 · Unrated" else "Q$q") }
                )
            }
        }

        Text("Year", style = MaterialTheme.typography.labelLarge)
        if (availableYears.isNotEmpty()) {
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                availableYears.forEach { y ->
                    FilterChip(
                        selected = year == y && customYear.isEmpty(),
                        onClick = {
                            selectedYear = if (year == y && customYear.isEmpty()) null else y
                            customYear = ""
                        },
                        label = { Text(y.toString()) }
                    )
                }
            }
        }
        OutlinedTextField(
            value = customYear,
            onValueChange = { value ->
                selectedYear = null
                customYear = value.filter { it.isDigit() }
            },
            isError = invalidYear,
            supportingText = if (invalidYear) ({ Text("Enter a year from 100 to 9999 or use the Mac tag card.") }) else null,
            label = { Text("Specific year") },
            singleLine = true,
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number)
        )

        Text("Month", style = MaterialTheme.typography.labelLarge)
        FlowRow(
            horizontalArrangement = Arrangement.spacedBy(8.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            MONTHS.forEachIndexed { i, name ->
                FilterChip(
                    selected = month == i + 1,
                    onClick = { month = if (month == i + 1) null else i + 1 },
                    label = { Text(name) }
                )
            }
        }

        if (month != null && year == null && !invalidYear) {
            Text("Without a year, the month is a dating hint.", style = MaterialTheme.typography.bodySmall)
        }

        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            OutlinedButton(onClick = { onApply(null, null, null) }, modifier = Modifier.weight(1f)) { Text("Skip (tag on Mac)") }
            Button(
                onClick = { onApply(quality?.takeIf { it > 0 }?.let { "Q$it" }, year, month) },
                modifier = Modifier.weight(1f),
                enabled = !invalidYear
            ) { Text("Apply & continue") }
        }
        // Escape hatch for an accidental End-segment tap: keep the current document open (does NOT end it).
        TextButton(onClick = onCancel, modifier = Modifier.align(Alignment.CenterHorizontally)) {
            Text("Cancel — keep shooting")
        }
        Spacer(Modifier.height(8.dp))
    }
}
