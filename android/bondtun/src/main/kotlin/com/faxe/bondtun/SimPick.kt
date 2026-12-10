package com.faxe.bondtun

/**
 * The SIMs that get their own data line request (SimLines, profile [Lines]
 * both-sims): every active SIM but the data SIM, which Android already runs.
 * With no data SIM chosen (dataSub < 0) nothing is asked: asking for a SIM's
 * data then could make Android switch data to it.
 */
fun otherSims(active: List<Int>, dataSub: Int): List<Int> =
    if (dataSub < 0) emptyList() else active.filter { it >= 0 && it != dataSub }.distinct()
