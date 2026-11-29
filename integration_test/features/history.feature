Feature: Trip history
  As a driver
  I want to review, edit and delete recorded trips
  So that my logbook stays correct

  Background:
    Given a clean database
    And the app is running

  Scenario: A completed trip appears in history
    When I start the {'Töihin'} route at {1000} km
    And I arrive at {1054} km
    And I open history
    Then I see {'Töihin'}
    And I do not see {'Ei ajohistoriaa'}

  Scenario: The edit-leg dialog opens from history
    When I start the {'Töihin'} route at {1000} km
    And I arrive at {1054} km
    And I open history
    And I tap {'Töihin'}
    Then I see {'Muokkaa merkintää'}

  Scenario: Editing a leg purpose and saving
    When I start the {'Töihin'} route at {1000} km
    And I arrive at {1054} km
    And I open history
    And I tap {'Töihin'}
    And I enter {'Päivitetty syy'} in the dialog {'Tarkoitus'} field
    And I tap the {'Tallenna'} dialog button
    Then I do not see {'Muokkaa merkintää'}

  Scenario: Delete a leg via swipe
    When I start the {'Töihin'} route at {1000} km
    And I arrive at {1054} km
    And I open history
    And I swipe {'Töihin'} left
    Then I see {'Poista merkintä'}
    When I tap the {'Poista'} dialog button
    Then I see {'Ei ajohistoriaa'}

  Scenario: Cancelling leg deletion keeps the leg
    When I start the {'Töihin'} route at {1000} km
    And I arrive at {1054} km
    And I open history
    And I swipe {'Töihin'} left
    And I tap the {'Peruuta'} dialog button
    Then I see {'Töihin'}

  Scenario: History shows a per-day total
    When I start the {'Töihin'} route at {1000} km
    And I arrive at {1100} km
    And I open history
    Then I see text containing {'100.0 km'}

  # A month's report is filed after the month ends, and the last working day
  # of the previous month usually has trips the previous report missed.
  Scenario: The PDF export defaults to the last working day of last month through this month
    When I start the {'Töihin'} route at {1000} km
    And I arrive at {1054} km
    And I open history
    And I open the PDF export
    Then the PDF export starts on the last working day of last month
    And the PDF export ends on the last day of this month

  Scenario: Exporting CSV offers opening it in an app
    When I start the {'Töihin'} route at {1000} km
    And I arrive at {1054} km
    And I open history
    And I export the CSV
    Then I see {'Avaa sovelluksessa'}

  Scenario: Opening an exported CSV launches an external app
    When I start the {'Töihin'} route at {1000} km
    And I arrive at {1054} km
    And I open history
    And I export the CSV
    And I tap {'Avaa sovelluksessa'}
    Then the file was opened in an external app

  Scenario: Sync without Google sign-in shows a notice
    When I start the {'Töihin'} route at {1000} km
    And I arrive at {1054} km
    And I open history
    And I sync to sheets
    Then I see {'Kirjaudu Googleen asetuksista'}

  Scenario: First sync creates the spreadsheet
    Given I am signed in to Google
    When I start the {'Töihin'} route at {1000} km
    And I arrive at {1054} km
    And I open history
    And I sync to sheets
    Then the {'sheet_id'} setting is {'test-sheet-id'}
    And I see text containing {'Synkronoitu'}

  Scenario: Losing access to the spreadsheet re-creates it and re-syncs
    Given I am signed in to Google
    And the configured spreadsheet is no longer accessible
    When I start the {'Töihin'} route at {1000} km
    And I arrive at {1054} km
    And I open history
    And I sync to sheets
    Then the {'sheet_id'} setting is {'test-sheet-id-2'}
    And I see text containing {'Synkronoitu'}

  Scenario: Status chips show draft count when drafts exist
    When a draft trip from {'Koti'} at {1000} km exists
    And I open history
    Then I see text containing {'luonnosta odottaa'}

  Scenario: Status chip shows unsynced count after completing a trip
    When I start the {'Töihin'} route at {1000} km
    And I arrive at {1054} km
    And I open history
    Then I see text containing {'synkronoimatta'}
