package com.vortx.android.advisories

import com.vortx.android.engine.EngineState
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class AdvisoryProjectionTest {
    @Test fun onlyTheSelectedDescriptionCanSupplyFactsAndRatingsRemainDistinct() {
        val json = """{"metaItems":[
            {"request":{"base":"catalog-a"},"content":{"type":"Ready","content":{
                "type":"movie","id":"film","name":"Synthetic",
                "links":[{"category":"imdb","name":"8.2"},{"category":"content rating","name":"R"}]}}},
            {"request":{"base":"catalog-b"},"content":{"type":"Ready","content":{
                "type":"movie","id":"film","name":"Synthetic",
                "contentAdvisories":[{"category":"sex","severity":"moderate"}]}}}
        ]}"""
        val first = EngineState.parseMetaDetail(json)!!
        assertNull(first.contentAdvisories)
        val second = EngineState.parseMetaDetail(json, listOf("catalog-b"))!!
        val subject = AdvisorySubject.title("movie", "film")!!
        assertEquals(mapOf(AdvisoryCategory.SEX to AdvisoryValue(Severity.MODERATE)), second.contentAdvisories!![subject])
        assertNull(second.imdbRating)
    }
}
