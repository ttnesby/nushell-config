// Gradle init-script for su-se-bakover: registrerer :web-regresjonstest:supLocal
// som kjører LocalApplicationWithTestdata, uten endringer i repoet.
// Brukes av `sup backend start`:
//   ./gradlew --init-script <denne fila> [-PsupPdf=stub|bygger|begge] :web-regresjonstest:supLocal
//
// -PsupPdf setter PDFBYGGER_LOCAL og PDFGEN_LOCAL på prosessen. Appen leser miljøvariabler
// før .env, så valget overstyrer en eventuell .env. Uten -PsupPdf gjelder .env eller standardverdiene.

allprojects {
    if (name == "web-regresjonstest") {
        afterEvaluate {
            val sourceSets = extensions.getByType(SourceSetContainer::class.java)
            val pdf = findProperty("supPdf")?.toString()
            if (pdf != null && pdf !in listOf("stub", "bygger", "begge")) {
                throw GradleException("supPdf må være stub, bygger eller begge, var '$pdf'")
            }
            tasks.register("supLocal", JavaExec::class.java) {
                group = "application"
                description = "Kjør LocalApplicationWithTestdata lokalt"
                classpath = sourceSets.getByName("test").runtimeClasspath
                mainClass.set("no.nav.su.se.bakover.web.LocalApplicationWithTestdataKt")
                // som IntelliJ: arbeidsmappe i repo-roten
                workingDir = rootProject.projectDir
                if (pdf != null) {
                    environment("PDFBYGGER_LOCAL", (pdf != "stub").toString())
                    environment("PDFGEN_LOCAL", (pdf == "begge").toString())
                }
            }
        }
    }
}
